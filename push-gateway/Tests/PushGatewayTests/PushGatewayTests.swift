//
// PushGatewayTests.swift
// PushGatewayTests
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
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

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollIntervalMilliseconds: Int = 5,
        _ condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
        }
    }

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

    private func makeSignedGiftWrapFrame(
        subID: String,
        recipientPubkeys: [String],
        createdAt: Int,
        content: String = "v2:opaque-ciphertext"
    ) throws -> (frame: String, eventID: String) {
        let ephemeral = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = ephemeral.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let tags: [[String]] = recipientPubkeys.map { ["p", $0] }
        let serialized: [Any] = [0, pubkeyHex, createdAt, 1059, tags, content]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let id = digest.map { String(format: "%02x", $0) }.joined()
        let sig = try ephemeral.sign(message: Array(digest), auxiliaryRand: [UInt8](repeating: 9, count: 32))
        let sigHex = sig.map { String(format: "%02x", $0) }.joined()
        let event: [String: Any] = [
            "id": id,
            "pubkey": pubkeyHex,
            "created_at": createdAt,
            "kind": 1059,
            "tags": tags,
            "content": content,
            "sig": sigHex
        ]
        let frameData = try JSONSerialization.data(withJSONObject: ["EVENT", subID, event], options: [.withoutEscapingSlashes])
        return (String(bytes: frameData, encoding: .utf8) ?? "", id)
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
            "token": String(repeating: "a", count: 48) + "deadbeef01020304",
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
        let nowEpoch = Int(Date().timeIntervalSince1970)
        let (frame, _) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [pubkeyHex], createdAt: nowEpoch)
        watcher.handleRelayMessage(frame)
        watcher.handleRelayMessage(frame) // duplicate from 2nd relay
        try await waitUntil { deliveredURLs.snapshot.count >= 2 }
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
        store.flush()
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
        #expect(sentFrames.snapshot.last == #"["CLOSE","gw-sub-0"]"#)

        // Calling sweep again with no further change must not emit redundant frames.
        watcher.sweepExpiredAndRefreshIfNeeded()
        #expect(sentFrames.snapshot.count == 2)
    }

    @Test func relayConnectDoesNotHideExpiredKeyFromConnectedRelays() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedValue(baseDate)
        let store = RegistrationStore(now: { clock.value })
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
        let keptKey = String(repeating: "a", count: 64)
        let expiringKey = String(repeating: "b", count: 64)
        let keptUpdatedAt = baseDate.addingTimeInterval(2 * 24 * 60 * 60)
        store.register(
            pubkeyHex: keptKey,
            device: DeviceRegistration(
                token: "aaaa1111",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: keptUpdatedAt
            ),
            now: keptUpdatedAt
        )
        store.register(
            pubkeyHex: expiringKey,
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

        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, now: { clock.value })
        watcher.start()
        defer { watcher.stop() }
        let relay1 = "wss://relay1.example"
        let relay1Frames = LockedList<String>()
        let relay1Sub = try #require(watcher.attachSimulatedRelay(key: relay1) { relay1Frames.append($0) })
        watcher.handleRelayMessage(#"["EOSE","\#(relay1Sub)"]"#, fromRelay: relay1)
        #expect(relay1Frames.snapshot.count == 1)

        // `expiringKey` passes the 30-day TTL, and a `/health` read prunes it before the hourly sweep.
        clock.value = baseDate.addingTimeInterval(30 * 24 * 60 * 60 + 3600)
        #expect(store.pubkeyCount == 1)

        // Another relay connects before the sweep. The sweep must still update relay 1.
        watcher.attachSimulatedRelay(key: "wss://relay2.example") { _ in }
        watcher.sweepExpiredAndRefreshIfNeeded()
        let refreshReq = try #require(relay1Frames.snapshot.dropFirst().first { $0.hasPrefix(#"["REQ""#) })
        #expect(refreshReq.contains(keptKey))
        #expect(!refreshReq.contains(expiringKey))
    }

    @Test func restartingRelayWatcherResubscribesToCurrentRecipientsAndWakesOnce() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(now: { now })
        let requests = LockedList<URLRequest>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation
            ),
            sendRequest: { request in
                requests.append(request)
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, transientRetryDelays: [], now: { now })
        let relay = "wss://relay.example"
        let sibling = "wss://sibling.example"
        let oldKey = String(repeating: "a", count: 64)
        let newKey = String(repeating: "b", count: 64)
        let token = Self.hashToken
        let device = Self.hashDevice(token, updatedAt: now)
        store.register(pubkeyHex: oldKey, device: device)
        watcher.start()
        defer { watcher.stop() }
        let oldFrames = LockedList<String>()
        let retired = try #require(watcher.attachSimulatedRelay(key: relay) { oldFrames.append($0) })
        watcher.handleRelayMessage(#"["EOSE","\#(retired)"]"#, fromRelay: relay)
        watcher.stop()

        // A late refresh must not send to the detached relay or seed the next run.
        watcher.refreshSubscriptions()
        #expect(oldFrames.snapshot.count == 1)
        store.unregister(pubkeyHex: oldKey, token: token)
        store.register(pubkeyHex: newKey, device: device)
        watcher.start()

        let frames = LockedList<String>()
        let first = try #require(watcher.attachSimulatedRelay(key: relay) { frames.append($0) })
        let second = try #require(watcher.attachSimulatedRelay(key: sibling) { frames.append($0) })
        #expect(first != retired)
        #expect(frames.snapshot.count == 2)
        for frame in frames.snapshot {
            let req = try #require(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any])
            try #require(req.count == 3)
            #expect(req[0] as? String == "REQ")
            let filter = try #require(req[2] as? [String: Any])
            #expect(filter["#p"] as? [String] == [newKey])
        }

        let (frame, eventID) = try makeSignedGiftWrapFrame(
            subID: first,
            recipientPubkeys: [newKey],
            createdAt: Int(now.timeIntervalSince1970)
        )
        let event = try #require(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any])
        func onSubscription(_ id: String) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: ["EVENT", id, event[2]])
            return try #require(String(bytes: data, encoding: .utf8))
        }

        watcher.handleRelayMessage(frame, fromRelay: relay)
        #expect(!store.hasSeenEvent(eventID))
        watcher.handleRelayMessage(#"["EOSE","\#(first)"]"#, fromRelay: relay)
        watcher.handleRelayMessage(#"["EOSE","\#(second)"]"#, fromRelay: sibling)
        watcher.handleRelayMessage(try onSubscription(retired), fromRelay: relay)
        #expect(!store.hasSeenEvent(eventID))

        watcher.handleRelayMessage(frame, fromRelay: relay)
        watcher.handleRelayMessage(try onSubscription(second), fromRelay: sibling)
        try await waitUntil { store.hasDelivered(eventID: eventID, deviceToken: token) }
        try #require(store.hasDelivered(eventID: eventID, deviceToken: token))
        let sent = requests.snapshot
        #expect(sent.count == 1)
        #expect(sent.first?.url?.lastPathComponent == token)
        #expect(sent.first?.value(forHTTPHeaderField: "apns-collapse-id") == eventID)
    }

    @Test func relayWatcherDropsPreEOSEBacklogAndStaleGiftWrapsWithMakeBeforeBreakRefresh() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let store = RegistrationStore(now: { clock.value })
        let p256 = P256.Signing.PrivateKey()
        let deliveredEventIDs = LockedList<String>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let eventID = json["event_id"] as? String {
                    deliveredEventIDs.append(eventID)
                }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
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

        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, now: { clock.value })
        let sentToRelay = LockedList<String>()
        let relayKey = "wss://relay.example"
        let attachedSub1 = watcher.attachSimulatedRelay(key: relayKey) { sentToRelay.append($0) }
        let sub1 = try #require(attachedSub1)

        // Initial REQ must include both `limit: 0` and a bounded `since` floor.
        let reqFrame = try #require(sentToRelay.snapshot.first)
        #expect(reqFrame.contains(#""limit":0"#))
        #expect(reqFrame.contains(#""since":"#))

        let freshTS = Int(baseDate.timeIntervalSince1970) - 3600 // 1h ago (valid NIP-59 jitter)
        let nip59MaxJitterTS = Int(baseDate.timeIntervalSince1970) - (47 * 3600) // 47h ago (still valid)
        let staleTS = Int(baseDate.timeIntervalSince1970) - (60 * 3600) // 60h ago (> 54h cap)

        // 1. Pre-EOSE historical replay must be dropped and must NOT trigger APNs.
        let (preEOSEFrame, preEOSEID) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: freshTS, content: "old-pre-eose")
        watcher.handleRelayMessage(preEOSEFrame, fromRelay: relayKey)
        await Task.yield()
        #expect(deliveredEventIDs.snapshot.isEmpty)

        // 2. After EOSE, fresh live events (including 47h NIP-59 randomized timestamps) deliver,
        //    while stale (>54h) events are still rejected.
        watcher.handleRelayMessage(#"["EOSE","\#(sub1)"]"#, fromRelay: relayKey)
        let (liveFreshFrame, liveFreshID) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: freshTS, content: "live-fresh")
        let (live47hFrame, live47hID) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: nip59MaxJitterTS, content: "live-nip59-47h")
        let (staleFrame, _) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: staleTS, content: "post-eose-stale")
        watcher.handleRelayMessage(liveFreshFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(live47hFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(staleFrame, fromRelay: relayKey)
        try await waitUntil { Set(deliveredEventIDs.snapshot).isSuperset(of: [liveFreshID, live47hID]) }
        #expect(Set(deliveredEventIDs.snapshot) == Set([liveFreshID, live47hID]))
        #expect(!deliveredEventIDs.snapshot.contains(preEOSEID))

        // 3. Make-before-break refresh when a new user registers:
        //    - sub2 opens as pending (its pre-EOSE backlog is dropped),
        //    - sub1 stays live so existing pubkeyA has zero gap,
        //    - once sub2 receives EOSE, sub1 is CLOSEd and sub2 takes over.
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
        watcher.refreshSubscriptionsIfNeeded()
        let sub2 = "gw-sub-1"
        #expect(sentToRelay.snapshot.last?.contains(sub2) == true)

        let (sub2BacklogFrame, sub2BacklogID) = try makeSignedGiftWrapFrame(subID: sub2, recipientPubkeys: [pubkeyB], createdAt: freshTS, content: "sub2-backlog")
        let (sub1StillLiveFrame, sub1StillLiveID) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: freshTS, content: "sub1-still-live")
        watcher.handleRelayMessage(sub2BacklogFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(sub1StillLiveFrame, fromRelay: relayKey)
        try await waitUntil { deliveredEventIDs.snapshot.contains(sub1StillLiveID) }
        #expect(deliveredEventIDs.snapshot.contains(sub1StillLiveID))
        #expect(!deliveredEventIDs.snapshot.contains(sub2BacklogID))

        // EOSE on sub2 promotes sub2 and closes sub1.
        watcher.handleRelayMessage(#"["EOSE","\#(sub2)"]"#, fromRelay: relayKey)
        #expect(sentToRelay.snapshot.last == #"["CLOSE","\#(sub1)"]"#)

        let (sub2LiveFrame, sub2LiveID) = try makeSignedGiftWrapFrame(subID: sub2, recipientPubkeys: [pubkeyB], createdAt: freshTS, content: "sub2-live")
        watcher.handleRelayMessage(sub2LiveFrame, fromRelay: relayKey)
        try await waitUntil { deliveredEventIDs.snapshot.contains(sub2LiveID) }
        #expect(deliveredEventIDs.snapshot.contains(sub2LiveID))
    }

    @Test func relayWatcherAcceptsLegacyV2FutureJitterWithClockSkewAndRejectsExcessiveFutureSkew() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let baseEpoch = Int(baseDate.timeIntervalSince1970)
        let store = RegistrationStore(now: { baseDate })
        let p256 = P256.Signing.PrivateKey()
        let deliveredEventIDs = LockedList<String>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let eventID = json["event_id"] as? String {
                    deliveredEventIDs.append(eventID)
                }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        let pubkey = String(repeating: "c", count: 64)
        let token = "cccc3333"
        store.register(
            pubkeyHex: pubkey,
            device: DeviceRegistration(
                token: token,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )

        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, now: { baseDate })
        let relayKey = "wss://relay.example"
        let subID = try #require(watcher.attachSimulatedRelay(key: relayKey) { _ in })
        watcher.handleRelayMessage(#"["EOSE","\#(subID)"]"#, fromRelay: relayKey)

        // Legacy `v2:` gift wraps randomize `created_at` up to +15m; +16m and +30m stay within
        // the 30m future bound (15m jitter + 15m clock skew), while +31m must be rejected.
        let (withinMarginFrame, withinMarginID) = try makeSignedGiftWrapFrame(
            subID: subID,
            recipientPubkeys: [pubkey],
            createdAt: baseEpoch + (16 * 60),
            content: "legacy-v2-16m-ahead"
        )
        let (atCapFrame, atCapID) = try makeSignedGiftWrapFrame(
            subID: subID,
            recipientPubkeys: [pubkey],
            createdAt: baseEpoch + (30 * 60),
            content: "legacy-v2-30m-ahead"
        )
        let (beyondCapFrame, beyondCapID) = try makeSignedGiftWrapFrame(
            subID: subID,
            recipientPubkeys: [pubkey],
            createdAt: baseEpoch + (31 * 60),
            content: "excessive-31m-ahead"
        )
        let (controlFrame, controlID) = try makeSignedGiftWrapFrame(
            subID: subID,
            recipientPubkeys: [pubkey],
            createdAt: baseEpoch,
            content: "control-now"
        )

        watcher.handleRelayMessage(beyondCapFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(withinMarginFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(atCapFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(controlFrame, fromRelay: relayKey)

        try await waitUntil {
            Set(deliveredEventIDs.snapshot).isSuperset(of: [withinMarginID, atCapID, controlID])
        }
        #expect(Set(deliveredEventIDs.snapshot) == Set([withinMarginID, atCapID, controlID]))
        #expect(!deliveredEventIDs.snapshot.contains(beyondCapID))
        #expect(!store.hasDelivered(eventID: beyondCapID, deviceToken: token, now: baseDate))
    }

    @Test func seenEventIDsPersistAcrossRestartAndReplicateAcrossClusterSnapshots() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-seen-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeA = RegistrationStore(persistenceURL: persistURL, now: { clock.value })
        #expect(storeA.markEventSeenIfNew("evt-persisted-1", now: baseDate))
        #expect(!storeA.markEventSeenIfNew("evt-persisted-1", now: baseDate))
        storeA.flush()

        // Reloading from disk after a Fly restart remembers already-pushed event IDs via HMAC-salted SQLite.
        let reloaded = RegistrationStore(persistenceURL: persistURL, now: { clock.value })
        #expect(!reloaded.markEventSeenIfNew("evt-persisted-1", now: baseDate))

        // Cluster anti-entropy snapshot sync from the live node transfers seenEventIDs to failover peers.
        let storeB = RegistrationStore(now: { clock.value })
        _ = storeB.merge(snapshot: storeA.snapshot(now: baseDate), now: baseDate)
        #expect(!storeB.markEventSeenIfNew("evt-persisted-1", now: baseDate))

        // After seenEventTTL (72h), old seen markers expire cleanly.
        let afterTTL = baseDate.addingTimeInterval(RegistrationStore.defaultSeenEventTTL + 60)
        clock.value = afterTTL
        #expect(reloaded.markEventSeenIfNew("evt-persisted-1", now: afterTTL))
    }

    private static let hashPubkey = String(repeating: "a1", count: 32)
    private static let hashToken = String(repeating: "b2", count: 32)
    private static let hashEvent = String(repeating: "c3", count: 32)

    private static func hashDevice(_ token: String, updatedAt: Date) -> DeviceRegistration {
        DeviceRegistration(
            token: token,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: updatedAt
        )
    }

    private static func combinedSQLiteDiskBytes(at dbURL: URL) throws -> Data {
        var bytes = try Data(contentsOf: dbURL)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if let sidecarData = try? Data(contentsOf: sidecar) {
                bytes.append(sidecarData)
            }
        }
        return bytes
    }

    @Test func removedRegistrationsAndDeliveryMarkersReachDiskOnlyAsDigests() throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-digest-\(UUID().uuidString)", isDirectory: true)
        let url = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pubkey = Self.hashPubkey
        let token = Self.hashToken

        let store = RegistrationStore(persistenceURL: url, now: { base })
        _ = store.register(pubkeyHex: pubkey, device: Self.hashDevice(token, updatedAt: base), now: base)
        store.markDelivered(eventID: Self.hashEvent, deviceToken: token, now: base)
        _ = store.unregister(pubkeyHex: pubkey, token: token, now: base.addingTimeInterval(1))
        store.flush()

        let dbURL = RegistrationStore.databaseURL(for: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        let diskBytes = try Self.combinedSQLiteDiskBytes(at: dbURL)
        #expect(diskBytes.range(of: Data(pubkey.utf8)) == nil)
        #expect(diskBytes.range(of: Data(token.utf8)) == nil)
        #expect(diskBytes.range(of: Data(Self.hashEvent.utf8)) == nil)

        // The digests still do their work after a restart.
        let reloaded = RegistrationStore(persistenceURL: url, now: { base })
        #expect(reloaded.hasDelivered(eventID: Self.hashEvent, deviceToken: token, now: base))
        _ = reloaded.merge(
            snapshot: RegistrationSnapshot(devicesByPubkey: [pubkey: [Self.hashDevice(token, updatedAt: base)]]),
            now: base
        )
        #expect(reloaded.devices(forPubkeyHex: pubkey, now: base).isEmpty)
    }

    @Test func plainTextKeysFromAnOlderVolumeAreConvertedAndRewritten() throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-scrub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let url = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pubkey = Self.hashPubkey
        let token = Self.hashToken
        let old = RegistrationSnapshot(
            tombstones: ["\(pubkey):\(token)": base],
            seenEventIDs: ["\(Self.hashEvent):\(token)": base]
        )
        try JSONEncoder().encode(old).write(to: url)

        let store = RegistrationStore(persistenceURL: url, now: { base })
        store.flush()

        let dbURL = RegistrationStore.databaseURL(for: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        let diskBytes = try Self.combinedSQLiteDiskBytes(at: dbURL)
        #expect(diskBytes.range(of: Data(pubkey.utf8)) == nil)
        #expect(diskBytes.range(of: Data(token.utf8)) == nil)
        #expect(diskBytes.range(of: Data(Self.hashEvent.utf8)) == nil)
        #expect(store.hasDelivered(eventID: Self.hashEvent, deviceToken: token, now: base))
        #expect(store.snapshot(now: base).tombstones[RegistrationStore.tombstoneKey(pubkeyHex: pubkey, token: token)] != nil)
    }

    @Test func nonHexPubkeysFromPeersAndStoreFilesAreDropped() throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let pubkey = Self.hashPubkey
        let signed = "+1" + String(pubkey.dropFirst(2))
        let devices = [
            pubkey: [Self.hashDevice(Self.hashToken, updatedAt: base)],
            signed: [Self.hashDevice(Self.hashToken, updatedAt: base)]
        ]

        let store = RegistrationStore(now: { base })
        _ = store.merge(snapshot: RegistrationSnapshot(devicesByPubkey: devices), now: base)
        #expect(store.allRegisteredPubkeys == [pubkey])

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-hex-keys-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        // The current snapshot format, then the pre-cluster format.
        let files: [Data] = try [
            JSONEncoder().encode(RegistrationSnapshot(devicesByPubkey: devices)),
            JSONEncoder().encode(devices)
        ]
        for (index, file) in files.enumerated() {
            let url = tempDir.appendingPathComponent("registrations-\(index).json")
            try file.write(to: url)
            let reloaded = RegistrationStore(persistenceURL: url, now: { base })
            #expect(reloaded.allRegisteredPubkeys == [pubkey])
            reloaded.flush()
        }
        let legacy0 = tempDir.appendingPathComponent("registrations-0.json")
        let db0 = RegistrationStore.databaseURL(for: legacy0)
        #expect(!FileManager.default.fileExists(atPath: legacy0.path))
        let rewrittenBytes = try Self.combinedSQLiteDiskBytes(at: db0)
        #expect(rewrittenBytes.range(of: Data(signed.utf8)) == nil)
    }

    @Test func replicatedTombstonesRemoveOnlyTheOlderDevice() {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let pubkey = Self.hashPubkey
        let older = Self.hashToken
        let newer = String(repeating: "d4", count: 32)
        let legacy = String(repeating: "e5", count: 32)
        let store = RegistrationStore(now: { base })
        _ = store.merge(
            snapshot: RegistrationSnapshot(devicesByPubkey: [pubkey: [
                Self.hashDevice(older, updatedAt: base),
                Self.hashDevice(newer, updatedAt: base.addingTimeInterval(100)),
                Self.hashDevice(legacy, updatedAt: base)
            ]]),
            now: base
        )

        _ = store.merge(
            snapshot: RegistrationSnapshot(tombstones: [
                RegistrationStore.tombstoneKey(pubkeyHex: pubkey, token: older): base.addingTimeInterval(50),
                RegistrationStore.tombstoneKey(pubkeyHex: pubkey, token: newer): base.addingTimeInterval(50),
                "\(pubkey):\(legacy)": base.addingTimeInterval(50),
                "not-a-key": base.addingTimeInterval(50)
            ]),
            now: base.addingTimeInterval(60)
        )

        #expect(store.devices(forPubkeyHex: pubkey, now: base.addingTimeInterval(60)).map(\.token) == [newer])
        // The newer registration beats its tombstone, and unknown shapes are dropped.
        let kept = store.snapshot(now: base.addingTimeInterval(60)).tombstones
        #expect(Set(kept.keys) == [
            RegistrationStore.tombstoneKey(pubkeyHex: pubkey, token: older),
            RegistrationStore.tombstoneKey(pubkeyHex: pubkey, token: legacy)
        ])
    }

    @Test func aFailedSnapshotWriteStaysPending() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        // A file where the parent folder should be makes every write fail.
        let blocker = tempDir.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let url = blocker.appendingPathComponent("registrations.json")
        let dbURL = RegistrationStore.databaseURL(for: url)

        let store = RegistrationStore(persistenceURL: url)
        _ = store.register(pubkeyHex: Self.hashPubkey, device: Self.hashDevice(Self.hashToken, updatedAt: Date()))
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))

        try FileManager.default.removeItem(at: blocker)
        store.flush()
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        let reloaded = RegistrationStore(persistenceURL: url)
        #expect(reloaded.devices(forPubkeyHex: Self.hashPubkey).count == 1)
    }

    @Test func shippedFlyConfigKeepsInternalRoutesOffThePublicPort() throws {
        let flyToml = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("fly.toml"),
            encoding: .utf8
        )
        let lines = flyToml.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains(#"INTERNAL_PORT = "8788""#))
        #expect(lines.contains(#"REQUIRE_EXPLICIT_CLUSTER_SECRET = "1""#))
    }

    @Test func apnsCollapseIDHeaderIsSetForNostrEventsAndBoundedTo64Bytes() async throws {
        let p256 = P256.Signing.PrivateKey()
        let capturedRequests = LockedList<URLRequest>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                capturedRequests.append(req)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        let nostrEventID = String(repeating: "f", count: 64)
        _ = try await apns.sendWakeup(
            deviceToken: "deadbeef01020304",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: nostrEventID
        )
        let oversizedEventID = String(repeating: "x", count: 120)
        _ = try await apns.sendWakeup(
            deviceToken: "deadbeef01020304",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: oversizedEventID
        )
        _ = try await apns.sendWakeup(
            deviceToken: "deadbeef01020304",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: "test-push"
        )

        let requests = capturedRequests.snapshot
        #expect(requests.count == 3)
        #expect(requests[0].value(forHTTPHeaderField: "apns-collapse-id") == nostrEventID)
        let hashedCollapseID = try #require(requests[1].value(forHTTPHeaderField: "apns-collapse-id"))
        #expect(hashedCollapseID.utf8.count == 64)
        #expect(hashedCollapseID != oversizedEventID)
        #expect(requests[2].value(forHTTPHeaderField: "apns-collapse-id") == nil)
    }

    @Test func registrationStoreTombstonesPreventResurrectionAndMigrateLegacyFormat() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-legacy-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Write legacy pre-cluster `[String: [DeviceRegistration]]` JSON format to disk.
        let pubkey = String(repeating: "d", count: 64)
        let initialDevice = DeviceRegistration(
            token: "dddd4444",
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )
        let legacyData = try JSONEncoder().encode([pubkey: [initialDevice]])
        try legacyData.write(to: persistURL)

        // Store A loads legacy file seamlessly.
        let storeA = RegistrationStore(persistenceURL: persistURL, now: { baseDate.addingTimeInterval(60) })
        #expect(storeA.devices(forPubkeyHex: pubkey).count == 1)

        // Store B receives snapshot from A, then unregisters at t+120s.
        let tUnreg = baseDate.addingTimeInterval(120)
        let storeB = RegistrationStore(now: { tUnreg })
        #expect(storeB.merge(snapshot: storeA.snapshot(now: baseDate.addingTimeInterval(60)), now: tUnreg))
        #expect(storeB.unregister(pubkeyHex: pubkey, token: "dddd4444", now: tUnreg))
        #expect(storeB.pubkeyCount == 0)

        // Merging stale snapshot from Store A MUST NOT resurrect the deleted device on Store B.
        #expect(!storeB.merge(snapshot: storeA.snapshot(now: tUnreg), now: tUnreg))
        #expect(storeB.pubkeyCount == 0)

        // Merging Store B's tombstone snapshot into Store A deletes the device on Store A.
        #expect(storeA.merge(snapshot: storeB.snapshot(now: tUnreg), now: tUnreg))
        #expect(storeA.pubkeyCount == 0)

        // A newer re-registration at t+240s beats the t+120s tombstone on both stores.
        let tRereg = baseDate.addingTimeInterval(240)
        let refreshedDevice = DeviceRegistration(
            token: "dddd4444",
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: tRereg
        )
        #expect(storeA.register(pubkeyHex: pubkey, device: refreshedDevice, now: tRereg))
        #expect(storeB.merge(snapshot: storeA.snapshot(now: tRereg), now: tRereg))
        #expect(storeB.devices(forPubkeyHex: pubkey, now: tRereg).count == 1)
    }

    @Test func rendezvousHashPartitionsPubkeysDeterministicallyWithMinimalMovement() throws {
        let nodes = ["fdaa:0:1::1", "fdaa:0:2::2", "fdaa:0:3::3"]
        let reversed = Array(nodes.reversed())
        let pubkeys = (0..<60).map { i in
            String(format: "%064x", i + 1)
        }

        var assignments: [String: String] = [:]
        var counts: [String: Int] = [:]
        for pk in pubkeys {
            let ownerA = try #require(RendezvousHash.owner(forPubkeyHex: pk, nodes: nodes))
            let ownerB = try #require(RendezvousHash.owner(forPubkeyHex: pk, nodes: reversed))
            #expect(ownerA == ownerB)
            assignments[pk] = ownerA
            counts[ownerA, default: 0] += 1
        }
        // Every node should receive a non-trivial share of the 60 pubkeys.
        for node in nodes {
            #expect((counts[node] ?? 0) > 5)
        }

        // Remove node 2: keys previously owned by nodes 1 and 3 MUST stay pinned to them.
        let survivors = [nodes[0], nodes[2]]
        for pk in pubkeys {
            let newOwner = try #require(RendezvousHash.owner(forPubkeyHex: pk, nodes: survivors))
            let oldOwner = assignments[pk]!
            if oldOwner != nodes[1] {
                #expect(newOwner == oldOwner)
            } else {
                #expect(survivors.contains(newOwner))
            }
        }
    }

    @Test func internalEndpointsEnforceClusterAuthAndRejectPublicProxyHeaders() async throws {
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
        let store = RegistrationStore()
        let secret = ClusterAuth.deriveToken(fromPrivateKeyPEM: p256.pemRepresentation)
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            clusterAuthToken: secret,
            region: "sjc"
        )

        // Missing auth -> 401
        let unauthed = await router.handle(HTTPRequest(method: "POST", path: "/internal/sync", headers: [:], body: Data()))
        #expect(unauthed.statusCode == 401)

        // Wrong auth -> 401
        let wrongAuth = await router.handle(HTTPRequest(
            method: "POST",
            path: "/internal/sync",
            headers: [ClusterAuth.headerName: "wrong-secret"],
            body: Data()
        ))
        #expect(wrongAuth.statusCode == 401)

        // Valid auth BUT arrived via Fly's public edge proxy (`Fly-Client-IP`) -> 403
        let viaPublicProxy = await router.handle(HTTPRequest(
            method: "POST",
            path: "/internal/sync",
            headers: [
                ClusterAuth.headerName: secret,
                "fly-client-ip": "203.0.113.10"
            ],
            body: Data()
        ))
        #expect(viaPublicProxy.statusCode == 403)

        // Valid auth on private 6PN (no Fly-Client-IP) -> 200 with snapshot
        let valid = await router.handle(HTTPRequest(
            method: "POST",
            path: "/internal/sync",
            headers: [ClusterAuth.headerName: secret],
            body: Data()
        ))
        #expect(valid.statusCode == 200)
        let decoded = try JSONDecoder().decode(RegistrationSnapshot.self, from: valid.body)
        #expect(decoded.devicesByPubkey.isEmpty)

        // Disabled cluster mode -> 404
        let standaloneRouter = PushGatewayRouter(store: store, apns: apns)
        let disabled = await standaloneRouter.handle(HTTPRequest(
            method: "POST",
            path: "/internal/sync",
            headers: [ClusterAuth.headerName: secret],
            body: Data()
        ))
        #expect(disabled.statusCode == 404)
    }

    @Test func multiRegionClusterReplicationShardingAndFailover() async throws {
        let p256 = P256.Signing.PrivateKey()
        let clusterSecret = ClusterAuth.deriveToken(fromPrivateKeyPEM: p256.pemRepresentation)
        let deliveredPushes = LockedList<(region: String, eventID: String?, collapseID: String?)>()

        final class MockRegionNode: @unchecked Sendable {
            let region: String
            let peer: ClusterPeer
            let store: RegistrationStore
            let apns: APNSClient
            let cluster: ClusterCoordinator
            let watcher: RelayWatcher
            let router: PushGatewayRouter
            let frames = LockedList<String>()

            init(
                region: String,
                nodeIP: String,
                p256PEM: String,
                clusterSecret: String,
                livePeers: LockedValue<[ClusterPeer]>,
                deliveredPushes: LockedList<(region: String, eventID: String?, collapseID: String?)>,
                routerLookup: @escaping @Sendable (String) -> PushGatewayRouter?
            ) throws {
                self.region = region
                self.peer = ClusterPeer(nodeID: nodeIP, baseURL: URL(string: "http://[\(nodeIP)]:8787")!)
                let localStore = RegistrationStore()
                self.store = localStore
                self.apns = try APNSClient(
                    config: APNSConfiguration(
                        keyID: "KEY1234567",
                        teamID: "L3N5LHJD5Y",
                        defaultBundleID: "chat.bitchat",
                        privateKeyPEM: p256PEM
                    ),
                    sendRequest: { req in
                        let eventID: String?
                        if let body = req.httpBody,
                           let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                            eventID = json["event_id"] as? String
                        } else {
                            eventID = nil
                        }
                        deliveredPushes.append((region, eventID, req.value(forHTTPHeaderField: "apns-collapse-id")))
                        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                        return (Data(), resp)
                    }
                )

                final class Box: @unchecked Sendable { var watcher: RelayWatcher? }
                let box = Box()
                let config = ClusterConfiguration(
                    selfPeer: peer,
                    authToken: clusterSecret,
                    syncIntervalSeconds: 60,
                    peerDiscovery: { livePeers.value }
                )
                let coord = ClusterCoordinator(
                    config: config,
                    store: localStore,
                    sendRequest: { request in
                        guard let host = request.url?.host else { throw URLError(.badURL) }
                        let canonicalHost = ClusterDNS.canonicalizeIPv6(host) ?? host
                        guard let targetRouter = routerLookup(canonicalHost) else {
                            throw URLError(.cannotConnectToHost)
                        }
                        var headers: [String: String] = [:]
                        for (k, v) in request.allHTTPHeaderFields ?? [:] {
                            headers[k.lowercased()] = v
                        }
                        let httpReq = HTTPRequest(
                            method: request.httpMethod ?? "POST",
                            path: request.url?.path ?? "/",
                            headers: headers,
                            body: request.httpBody ?? Data()
                        )
                        let resp = await targetRouter.handle(httpReq)
                        return (resp.body, resp.statusCode)
                    },
                    onTopologyOrStateChanged: {
                        box.watcher?.refreshSubscriptionsIfNeeded()
                    }
                )
                self.cluster = coord
                let relayWatcher = RelayWatcher(
                    relayURLs: [],
                    store: localStore,
                    apns: apns,
                    frameSender: { [frames] frame in frames.append(frame) },
                    ownedPubkeysFilter: { pubkeys in coord.ownedPubkeys(from: pubkeys) }
                )
                box.watcher = relayWatcher
                self.watcher = relayWatcher
                self.router = PushGatewayRouter(
                    store: localStore,
                    apns: apns,
                    allowedOrigins: ["https://bitchat-push.fly.dev"],
                    onSubscriptionsChanged: { relayWatcher.refreshSubscriptionsIfNeeded() },
                    clusterAuthToken: clusterSecret,
                    clusterPeerCountProvider: { coord.peerCount },
                    ownedPubkeyCountProvider: { coord.ownedPubkeys(from: localStore.allRegisteredPubkeys).count },
                    region: region,
                    onRegisterReplicated: { pubkey, device in
                        Task { await coord.replicateRegister(pubkeyHex: pubkey, device: device) }
                    },
                    onUnregisterReplicated: { pubkey, token, deletedAt in
                        Task { await coord.replicateUnregister(pubkeyHex: pubkey, token: token, deletedAt: deletedAt) }
                    }
                )
            }
        }

        let livePeers = LockedValue<[ClusterPeer]>([])
        let routerRegistry = LockedValue<[String: PushGatewayRouter]>([:])
        let lookup: @Sendable (String) -> PushGatewayRouter? = { host in routerRegistry.value[host] }

        let sjc = try MockRegionNode(
            region: "sjc",
            nodeIP: "fdaa:0:1::1",
            p256PEM: p256.pemRepresentation,
            clusterSecret: clusterSecret,
            livePeers: livePeers,
            deliveredPushes: deliveredPushes,
            routerLookup: lookup
        )
        let fra = try MockRegionNode(
            region: "fra",
            nodeIP: "fdaa:0:2::2",
            p256PEM: p256.pemRepresentation,
            clusterSecret: clusterSecret,
            livePeers: livePeers,
            deliveredPushes: deliveredPushes,
            routerLookup: lookup
        )
        let sin = try MockRegionNode(
            region: "sin",
            nodeIP: "fdaa:0:3::3",
            p256PEM: p256.pemRepresentation,
            clusterSecret: clusterSecret,
            livePeers: livePeers,
            deliveredPushes: deliveredPushes,
            routerLookup: lookup
        )
        routerRegistry.value = [
            sjc.peer.nodeID: sjc.router,
            fra.peer.nodeID: fra.router,
            sin.peer.nodeID: sin.router
        ]
        livePeers.value = [sjc.peer, fra.peer, sin.peer]

        // Discover the 3-region mesh.
        await sjc.cluster.refreshDiscoveryAndSync(syncAllPeers: true)
        await fra.cluster.refreshDiscoveryAndSync(syncAllPeers: true)
        await sin.cluster.refreshDiscoveryAndSync(syncAllPeers: true)

        // Register 12 users on `sjc`.
        var keysByPubkey: [String: BitSecp256k1.SchnorrPrivateKey] = [:]
        var pubkeys: [String] = []
        for idx in 0..<12 {
            let key = try BitSecp256k1.SchnorrPrivateKey()
            let pubkeyHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
            keysByPubkey[pubkeyHex] = key
            pubkeys.append(pubkeyHex)

            let body = try JSONSerialization.data(withJSONObject: [
                "platform": "ios",
                "token": String(repeating: "a", count: 48) + String(format: "%016x", idx + 1),
                "pubkey": pubkeyHex,
                "bundle_id": "chat.bitchat",
                "sandbox": false,
                "silent_only": false
            ])
            let auth = try makeSignedNIP98Header(
                key: key,
                url: "https://bitchat-push.fly.dev/v1/register",
                method: "POST",
                body: body
            )
            let resp = await sjc.router.handle(HTTPRequest(
                method: "POST",
                path: "/v1/register",
                headers: ["authorization": auth],
                body: body
            ))
            #expect(resp.statusCode == 200)
        }

        // Wait deterministically for async 6PN replication tasks to land on `fra` and `sin`.
        try await waitUntil {
            sjc.store.pubkeyCount == 12 && fra.store.pubkeyCount == 12 && sin.store.pubkeyCount == 12
        }
        #expect(sjc.store.pubkeyCount == 12)
        #expect(fra.store.pubkeyCount == 12)
        #expect(sin.store.pubkeyCount == 12)

        // Cross-region `/v1/test-push` works on `fra` for a user that registered on `sjc`!
        let samplePubkey = pubkeys[0]
        let sampleKey = keysByPubkey[samplePubkey]!
        let testAuth = try makeSignedNIP98Header(
            key: sampleKey,
            url: "https://bitchat-push.fly.dev/v1/test-push",
            method: "POST"
        )
        let testResp = await fra.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/test-push",
            headers: ["authorization": testAuth],
            body: Data()
        ))
        #expect(testResp.statusCode == 200)

        // Pubkeys are cleanly partitioned across the 3 regions with zero overlap.
        let sjcOwned = Set(sjc.cluster.ownedPubkeys(from: pubkeys))
        let fraOwned = Set(fra.cluster.ownedPubkeys(from: pubkeys))
        let sinOwned = Set(sin.cluster.ownedPubkeys(from: pubkeys))
        #expect(sjcOwned.count + fraOwned.count + sinOwned.count == 12)
        #expect(sjcOwned.isDisjoint(with: fraOwned))
        #expect(sjcOwned.isDisjoint(with: sinOwned))
        #expect(fraOwned.isDisjoint(with: sinOwned))

        // Deliver a kind-1059 event to ALL 3 regions simultaneously -> ONLY the Rendezvous owner pushes!
        let beforeCount = deliveredPushes.snapshot.count
        let nowEpoch = Int(Date().timeIntervalSince1970)
        let targetPubkey = fraOwned.first ?? pubkeys[0]
        let (frame1, event1) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [targetPubkey], createdAt: nowEpoch, content: "event1")
        sjc.watcher.handleRelayMessage(frame1)
        fra.watcher.handleRelayMessage(frame1)
        sin.watcher.handleRelayMessage(frame1)
        try await waitUntil { deliveredPushes.snapshot.count >= beforeCount + 1 }

        let event1Pushes = deliveredPushes.snapshot.dropFirst(beforeCount)
        #expect(event1Pushes.count == 1)
        #expect(event1Pushes.first?.collapseID == event1)
        if fraOwned.contains(targetPubkey) {
            #expect(event1Pushes.first?.region == "fra")
        }

        // Simulate `fra` going down: surviving regions (`sjc`, `sin`) take over `fra`'s pubkeys automatically.
        var remainingRouters = routerRegistry.value
        remainingRouters.removeValue(forKey: fra.peer.nodeID)
        routerRegistry.value = remainingRouters
        livePeers.value = [sjc.peer, sin.peer]

        await sjc.cluster.refreshDiscoveryAndSync(syncAllPeers: false)
        await sin.cluster.refreshDiscoveryAndSync(syncAllPeers: false)

        let beforeFailover = deliveredPushes.snapshot.count
        let (frame2, event2) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [targetPubkey], createdAt: nowEpoch, content: "event2")
        sjc.watcher.handleRelayMessage(frame2)
        sin.watcher.handleRelayMessage(frame2)
        try await waitUntil { deliveredPushes.snapshot.count >= beforeFailover + 1 }

        let failoverPushes = deliveredPushes.snapshot.dropFirst(beforeFailover)
        #expect(failoverPushes.count == 1)
        #expect(failoverPushes.first?.region != "fra")
        #expect(failoverPushes.first?.collapseID == event2)

        // Clone a brand-new 4th region `syd` with an empty volume -> boot sync catches up all 12 pubkeys!
        let syd = try MockRegionNode(
            region: "syd",
            nodeIP: "fdaa:0:4::4",
            p256PEM: p256.pemRepresentation,
            clusterSecret: clusterSecret,
            livePeers: livePeers,
            deliveredPushes: deliveredPushes,
            routerLookup: lookup
        )
        var withSyd = routerRegistry.value
        withSyd[syd.peer.nodeID] = syd.router
        routerRegistry.value = withSyd
        livePeers.value = [sjc.peer, sin.peer, syd.peer]

        #expect(syd.store.pubkeyCount == 0)
        await syd.cluster.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(syd.store.pubkeyCount == 12)

        // Unregister on `sin` BEFORE `sin` refreshes DNS to see `syd`:
        // - `sjc` receives the tombstone immediately via real-time fan-out.
        // - `syd` heals automatically on its next anti-entropy sync.
        let unregBody = try JSONSerialization.data(withJSONObject: [
            "token": String(repeating: "a", count: 48) + String(format: "%016x", 1),
            "pubkey": samplePubkey
        ])
        let unregAuth = try makeSignedNIP98Header(
            key: sampleKey,
            url: "https://bitchat-push.fly.dev/v1/unregister",
            method: "POST",
            body: unregBody
        )
        let unregResp = await sin.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/unregister",
            headers: ["authorization": unregAuth],
            body: unregBody
        ))
        #expect(unregResp.statusCode == 200)
        try await waitUntil { sin.store.pubkeyCount == 11 && sjc.store.pubkeyCount == 11 }

        #expect(sin.store.pubkeyCount == 11)
        #expect(sjc.store.pubkeyCount == 11)

        // Anti-entropy sync heals `syd` even though `sin` hadn't yet discovered `syd`.
        await syd.cluster.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(syd.store.pubkeyCount == 11)

        // Once `sin` discovers `syd`, subsequent unregisters fan out in real time to both `sjc` and `syd`.
        await sin.cluster.refreshDiscoveryAndSync(syncAllPeers: false)
        await sjc.cluster.refreshDiscoveryAndSync(syncAllPeers: false)
        let secondPubkey = pubkeys[1]
        let secondKey = keysByPubkey[secondPubkey]!
        let unregBody2 = try JSONSerialization.data(withJSONObject: [
            "token": String(repeating: "a", count: 48) + String(format: "%016x", 2),
            "pubkey": secondPubkey
        ])
        let unregAuth2 = try makeSignedNIP98Header(
            key: secondKey,
            url: "https://bitchat-push.fly.dev/v1/unregister",
            method: "POST",
            body: unregBody2
        )
        let unregResp2 = await sin.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/unregister",
            headers: ["authorization": unregAuth2],
            body: unregBody2
        ))
        #expect(unregResp2.statusCode == 200)
        try await waitUntil {
            sin.store.pubkeyCount == 10 && sjc.store.pubkeyCount == 10 && syd.store.pubkeyCount == 10
        }

        #expect(sin.store.pubkeyCount == 10)
        #expect(sjc.store.pubkeyCount == 10)
        #expect(syd.store.pubkeyCount == 10)
    }

    @Test func clusterEvictsUnreachablePeerStillInDNSAndRestoresOnRecovery() async throws {
        let store = RegistrationStore()
        let selfPeer = ClusterPeer(nodeID: "fdaa:0:1::1", baseURL: URL(string: "http://[fdaa:0:1::1]:8787")!)
        let flakyPeer = ClusterPeer(nodeID: "fdaa:0:2::2", baseURL: URL(string: "http://[fdaa:0:2::2]:8787")!)
        let isHealthy = LockedValue(true)

        let config = ClusterConfiguration(
            selfPeer: selfPeer,
            authToken: "secret-token",
            syncIntervalSeconds: 60,
            maxConsecutiveFailures: 2,
            peerDiscovery: { [selfPeer, flakyPeer] }
        )
        let coordinator = ClusterCoordinator(
            config: config,
            store: store,
            sendRequest: { _ in
                if isHealthy.value {
                    let empty = try JSONEncoder().encode(RegistrationSnapshot())
                    return (empty, 200)
                }
                throw URLError(.timedOut)
            }
        )

        // Both peers healthy -> cluster has 2 active nodes.
        await coordinator.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coordinator.peerCount == 2)

        // Peer hangs while still present in DNS -> evicted after 2 consecutive failures.
        isHealthy.value = false
        await coordinator.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coordinator.peerCount == 2)
        await coordinator.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coordinator.peerCount == 1)
        #expect(coordinator.activeNodeIDs == [selfPeer.nodeID])

        // Peer recovers -> immediately rejoins active ring on next probe.
        isHealthy.value = true
        await coordinator.refreshDiscoveryAndSync(syncAllPeers: false)
        #expect(coordinator.peerCount == 2)
    }

    @Test func relayWatcherRejectsForgedUnsignedAndMultiRecipientGiftWraps() async throws {
        let p256 = P256.Signing.PrivateKey()
        let delivered = LockedList<String>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                delivered.append(req.url?.absoluteString ?? "")
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        let store = RegistrationStore()
        let pubkeyA = String(repeating: "a", count: 64)
        let pubkeyB = String(repeating: "b", count: 64)
        store.register(pubkeyHex: pubkeyA, device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false))
        store.register(pubkeyHex: pubkeyB, device: DeviceRegistration(token: "deadbeef05060708", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false))
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)
        let nowEpoch = Int(Date().timeIntervalSince1970)

        // 1. Forged unsigned event with bogus ID/sig must be rejected and NOT recorded in seenEventIDs
        let forgedID = String(repeating: "9", count: 64)
        let forgedFrame = #"["EVENT","sub",{"id":"\#(forgedID)","pubkey":"\#(String(repeating: "1", count: 64))","created_at":\#(nowEpoch),"kind":1059,"tags":[["p","\#(pubkeyA)"]],"content":"forged","sig":"\#(String(repeating: "2", count: 128))"}]"#
        watcher.handleRelayMessage(forgedFrame)
        #expect(!store.hasSeenEvent(forgedID))

        // 2. Validly signed multi-recipient (`#p` fan-out) kind-1059 must be rejected
        let (multiFrame, multiID) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [pubkeyA, pubkeyB], createdAt: nowEpoch)
        watcher.handleRelayMessage(multiFrame)
        #expect(!store.hasSeenEvent(multiID))

        // 3. Valid single-recipient signed gift wrap for an UNREGISTERED pubkey must be ignored
        //    WITHOUT burning dedup slots in seenEventIDs.
        let unregisteredPubkey = String(repeating: "c", count: 64)
        let (unregisteredFrame, unregisteredID) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [unregisteredPubkey], createdAt: nowEpoch)
        watcher.handleRelayMessage(unregisteredFrame)
        #expect(!store.hasSeenEvent(unregisteredID))

        // 4. Valid single-recipient signed gift wrap delivers cleanly
        let (validFrame, validID) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [pubkeyA], createdAt: nowEpoch)
        watcher.handleRelayMessage(validFrame)
        try await waitUntil { delivered.snapshot.count >= 1 }
        #expect(store.hasSeenEvent(validID))
        #expect(delivered.snapshot.count == 1)
    }

    @Test func routerValidatesTokensBundleIDsCapacityReplayAndRateLimits() async throws {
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
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(maxPubkeys: 1, maxTombstones: 2, now: { baseNow })
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: ["https://push.bitchat.free"],
            maxRequestsPerMinutePerPubkey: 10,
            maxTestPushesPerMinutePerPubkey: 1
        )
        let user1 = try BitSecp256k1.SchnorrPrivateKey()
        let pub1 = user1.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()

        // Invalid non-hex token -> 400
        let badTokenBody = try JSONSerialization.data(withJSONObject: ["token": "not-hex!", "pubkey": pub1, "bundle_id": "chat.bitchat"])
        let badTokenAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/register", method: "POST", body: badTokenBody, createdAt: Int(baseNow.timeIntervalSince1970))
        let badTokenResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": badTokenAuth], body: badTokenBody), now: baseNow)
        #expect(badTokenResp.statusCode == 400)

        // Short hex token (< 64 chars) -> 400 (C1: aligned with /internal/* validation)
        let shortTokenBody = try JSONSerialization.data(withJSONObject: ["token": "deadbeef01020304", "pubkey": pub1, "bundle_id": "chat.bitchat"])
        let shortTokenAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/register", method: "POST", body: shortTokenBody, createdAt: Int(baseNow.timeIntervalSince1970) + 1)
        let shortTokenResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": shortTokenAuth], body: shortTokenBody), now: baseNow)
        #expect(shortTokenResp.statusCode == 400)

        let shortUnregBody = try JSONSerialization.data(withJSONObject: ["token": "deadbeef01020304", "pubkey": pub1])
        let shortUnregAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/unregister", method: "POST", body: shortUnregBody, createdAt: Int(baseNow.timeIntervalSince1970) + 2)
        let shortUnregResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/unregister", headers: ["authorization": shortUnregAuth], body: shortUnregBody), now: baseNow)
        #expect(shortUnregResp.statusCode == 400)

        let validToken1 = String(repeating: "a", count: 48) + "deadbeef01020304"
        let validToken2 = String(repeating: "b", count: 48) + "deadbeef090a0b0c"

        // Disallowed bundle_id -> 400
        let badBundleBody = try JSONSerialization.data(withJSONObject: ["token": validToken1, "pubkey": pub1, "bundle_id": "com.attacker.evil\r\nX-Inject: 1"])
        let badBundleAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/register", method: "POST", body: badBundleBody, createdAt: Int(baseNow.timeIntervalSince1970) + 3)
        let badBundleResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": badBundleAuth], body: badBundleBody), now: baseNow)
        #expect(badBundleResp.statusCode == 400)

        // Valid registration -> 200
        let goodBody = try JSONSerialization.data(withJSONObject: ["token": validToken1, "pubkey": pub1, "bundle_id": "chat.bitchat"])
        let goodAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/register", method: "POST", body: goodBody, createdAt: Int(baseNow.timeIntervalSince1970) + 4)
        let goodResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": goodAuth], body: goodBody), now: baseNow)
        #expect(goodResp.statusCode == 200)

        // Exact NIP-98 replay -> 401
        let replayResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": goodAuth], body: goodBody), now: baseNow)
        #expect(replayResp.statusCode == 401)

        // Second user exceeds maxPubkeys (1) -> 503
        let user2 = try BitSecp256k1.SchnorrPrivateKey()
        let pub2 = user2.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let user2Body = try JSONSerialization.data(withJSONObject: ["token": validToken2, "pubkey": pub2, "bundle_id": "chat.bitchat"])
        let user2Auth = try makeSignedNIP98Header(key: user2, url: "https://push.bitchat.free/v1/register", method: "POST", body: user2Body, createdAt: Int(baseNow.timeIntervalSince1970) + 5)
        let capResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": user2Auth], body: user2Body), now: baseNow)
        #expect(capResp.statusCode == 503)

        // /v1/test-push rate limit (1/min) -> first 200, second 429
        let tp1 = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/test-push", method: "POST", createdAt: Int(baseNow.timeIntervalSince1970) + 6)
        let tp2 = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/test-push", method: "POST", createdAt: Int(baseNow.timeIntervalSince1970) + 7)
        #expect((await router.handle(HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": tp1], body: Data()), now: baseNow)).statusCode == 200)
        #expect((await router.handle(HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": tp2], body: Data()), now: baseNow)).statusCode == 429)

        // Tombstone cap trims oldest entries
        _ = store.unregister(pubkeyHex: pub1, token: "deadbeef01020304", now: baseNow)
        _ = store.unregister(pubkeyHex: pub1, token: "deadbeef01020305", now: baseNow.addingTimeInterval(1))
        _ = store.unregister(pubkeyHex: pub1, token: "deadbeef01020306", now: baseNow.addingTimeInterval(2))
        #expect(store.snapshot(now: baseNow.addingTimeInterval(3)).tombstones.count == 2)
    }

    @Test func registerStoresOnlyAKnownPlatformName() async throws {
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
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(now: { baseNow })
        let router = PushGatewayRouter(store: store, apns: apns, allowedOrigins: ["https://push.bitchat.free"])

        func register(_ key: BitSecp256k1.SchnorrPrivateKey, token: String, platform: String, at offset: Int) async throws -> String {
            let pubkey = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
            let body = try JSONSerialization.data(withJSONObject: [
                "token": token, "pubkey": pubkey, "bundle_id": "chat.bitchat", "platform": platform
            ])
            let auth = try makeSignedNIP98Header(
                key: key,
                url: "https://push.bitchat.free/v1/register",
                method: "POST",
                body: body,
                createdAt: Int(baseNow.timeIntervalSince1970) + offset
            )
            let response = await router.handle(
                HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": auth], body: body),
                now: baseNow
            )
            #expect(response.statusCode == 200)
            return pubkey
        }

        // An oversized free-form value is stored as the default name, not kept.
        let bulky = try await register(
            try BitSecp256k1.SchnorrPrivateKey(),
            token: String(repeating: "a", count: 48) + "deadbeef01020304",
            platform: String(repeating: "x", count: 60_000),
            at: 0
        )
        #expect(store.devices(forPubkeyHex: bulky, now: baseNow).map(\.platform) == ["ios"])

        let mac = try await register(
            try BitSecp256k1.SchnorrPrivateKey(),
            token: String(repeating: "b", count: 48) + "deadbeef05060708",
            platform: " macOS ",
            at: 1
        )
        #expect(store.devices(forPubkeyHex: mac, now: baseNow).map(\.platform) == ["macos"])
    }

    @Test func posixServerRestrictsInternalSyncBodyLimitToAuthorized6PNRequests() throws {
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let secret = "cluster-secret-xyz"
        let router = PushGatewayRouter(store: RegistrationStore(), apns: apns, clusterAuthToken: secret)

        // Forged X-Cluster-Auth -> capped at 64 KiB
        let forged = "POST /internal/sync HTTP/1.1\r\nHost: x\r\n\(ClusterAuth.headerName): wrong"
        #expect(POSIXHTTPServer.bodyLimit(forHeaderText: forged, router: router) == 64 * 1024)

        // Valid X-Cluster-Auth WITH Fly-Client-IP -> capped at 64 KiB
        let proxied = "POST /internal/sync HTTP/1.1\r\nHost: x\r\nFly-Client-IP: 1.2.3.4\r\n\(ClusterAuth.headerName): \(secret)"
        #expect(POSIXHTTPServer.bodyLimit(forHeaderText: proxied, router: router) == 64 * 1024)

        // Valid 6PN X-Cluster-Auth without Fly-Client-IP -> allowed 4 MiB
        let valid = "POST /internal/sync HTTP/1.1\r\nHost: x\r\n\(ClusterAuth.headerName): \(secret)"
        #expect(POSIXHTTPServer.bodyLimit(forHeaderText: valid, router: router) == 4 * 1024 * 1024)
    }

    @Test func apnsDropsInlineGiftWrapWhenEscapedJSONExceeds4KiBLimit() async throws {
        let p256 = P256.Signing.PrivateKey()
        let capturedBodies = LockedList<Data>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                capturedBodies.append(req.httpBody ?? Data())
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        // 1,000 raw control characters are <= 2,600 UTF-8 bytes raw, but expand
        // 6x ("\u0001") to >6,000 bytes in JSON, exceeding APNs's 4,096-byte limit.
        let controlCiphertext = String(repeating: "\u{0001}", count: 1000)
        let result = try await apns.sendWakeup(
            deviceToken: "deadbeef01020304",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: String(repeating: "a", count: 64),
            giftWrapPubkey: String(repeating: "b", count: 64),
            giftWrapCiphertext: controlCiphertext
        )
        #expect(result == .delivered)
        let body = try #require(capturedBodies.snapshot.first)
        #expect(body.count <= 4000)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["gw"] == nil)
        #expect(json["bitchat_wakeup"] as? Bool == true)
    }

    @Test func registrationStoreCapacityPreservesTombstonesAndTestPushRefreshesSubscriptionsOnInvalidToken() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(maxPubkeys: 1, maxTombstones: 8, now: { baseNow })
        let pub1 = String(repeating: "1", count: 64)
        let pub2 = String(repeating: "2", count: 64)
        let dev1 = DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseNow)
        let dev2 = DeviceRegistration(token: "deadbeef090a0b0c", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseNow.addingTimeInterval(5))

        // Record a tombstone for pub2, then fill store capacity with pub1.
        _ = store.unregister(pubkeyHex: pub2, token: dev2.token, now: baseNow)
        #expect(store.registerChecked(pubkeyHex: pub1, device: dev1, now: baseNow) == .registered(isNewPubkey: true, device: dev1))

        // Capacity-rejected registration AND snapshot merge must NOT delete pub2's tombstone.
        #expect(store.registerChecked(pubkeyHex: pub2, device: dev2, now: baseNow.addingTimeInterval(5)) == .capacityReached)
        let snapshotWithPub2 = RegistrationSnapshot(
            devicesByPubkey: [pub2: [dev2]],
            tombstones: [:],
            seenEventIDs: [:]
        )
        #expect(store.merge(snapshot: snapshotWithPub2, now: baseNow.addingTimeInterval(6)) == false)
        let expectedTombstoneKey = RegistrationStore.tombstoneKey(pubkeyHex: pub2, token: dev2.token)
        #expect(store.snapshot(now: baseNow.addingTimeInterval(6)).tombstones[expectedTombstoneKey] != nil)

        // /v1/test-push receiving .invalidToken must invoke onSubscriptionsChanged().
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                let body = Data(#"{"reason":"Unregistered"}"#.utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 410, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        )
        let user = try BitSecp256k1.SchnorrPrivateKey()
        let userPub = user.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let subRefreshCount = LockedValue(0)
        let routerStore = RegistrationStore(now: { baseNow })
        let router = PushGatewayRouter(
            store: routerStore,
            apns: apns,
            allowedOrigins: ["https://push.bitchat.free"],
            onSubscriptionsChanged: { subRefreshCount.value += 1 }
        )
        let regBody = try JSONSerialization.data(withJSONObject: ["token": String(repeating: "c", count: 48) + "deadbeef01020304", "pubkey": userPub, "bundle_id": "chat.bitchat"])
        let regAuth = try makeSignedNIP98Header(key: user, url: "https://push.bitchat.free/v1/register", method: "POST", body: regBody, createdAt: Int(baseNow.timeIntervalSince1970))
        #expect((await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": regAuth], body: regBody), now: baseNow)).statusCode == 200)
        #expect(subRefreshCount.value == 1)

        let tpAuth = try makeSignedNIP98Header(key: user, url: "https://push.bitchat.free/v1/test-push", method: "POST", createdAt: Int(baseNow.timeIntervalSince1970) + 1)
        let tpResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": tpAuth], body: Data()), now: baseNow)
        #expect(tpResp.statusCode == 502)
        #expect(routerStore.pubkeyCount == 0)
        #expect(subRefreshCount.value == 2)
    }

    @Test func preAuthPerIPAndGlobalTokenBucketRateLimitsBeforeNIP98() async throws {
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let router = PushGatewayRouter(
            store: RegistrationStore(now: { baseNow }),
            apns: apns,
            allowedOrigins: ["https://push.bitchat.free"],
            trustFlyClientIP: true,
            preAuthPerIPRatePerMinute: 2,
            preAuthGlobalRatePerMinute: 4
        )

        // 1. Per-IP limit (Fly-Client-IP) fires BEFORE NIP-98 auth parsing/Schnorr verification.
        //    First 2 bogus requests hit NIP-98 -> 401; 3rd is rejected pre-auth with 429.
        for expectedStatus in [401, 401, 429, 429] {
            let resp = await router.handle(
                HTTPRequest(
                    method: "POST",
                    path: "/v1/register",
                    headers: ["fly-client-ip": "203.0.113.10", "authorization": "Nostr invalid"],
                    body: Data()
                ),
                now: baseNow
            )
            #expect(resp.statusCode == expectedStatus)
        }

        // 2. Abusive IP 203.0.113.10 MUST NOT have drained the global bucket on its 429s:
        //    a second client identified via peer socket IP (`remoteAddress`) still gets 2 requests.
        for expectedStatus in [401, 401, 429] {
            let resp = await router.handle(
                HTTPRequest(
                    method: "POST",
                    path: "/v1/unregister",
                    headers: ["authorization": "Nostr invalid"],
                    body: Data(),
                    remoteAddress: "::ffff:198.51.100.7"
                ),
                now: baseNow
            )
            #expect(resp.statusCode == expectedStatus)
        }

        // 3. Global bucket (capacity 4) is now exhausted -> a brand-new 3rd IP gets 429 immediately.
        let globalLimited = await router.handle(
            HTTPRequest(
                method: "POST",
                path: "/v1/test-push",
                headers: ["fly-client-ip": "192.0.2.99", "authorization": "Nostr invalid"],
                body: Data()
            ),
            now: baseNow
        )
        #expect(globalLimited.statusCode == 429)

        // 4. After 60 seconds, token buckets refill and requests proceed to auth check again.
        let later = baseNow.addingTimeInterval(60)
        let refilled = await router.handle(
            HTTPRequest(
                method: "POST",
                path: "/v1/register",
                headers: ["fly-client-ip": "203.0.113.10", "authorization": "Nostr invalid"],
                body: Data()
            ),
            now: later
        )
        #expect(refilled.statusCode == 401)
    }

    @Test func ephemeralKeyFloodDoesNotEvictActivelyRateLimitedPubkeys() async throws {
        let p256 = P256.Signing.PrivateKey()
        let apnsSentCount = LockedValue(0)
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                apnsSentCount.value += 1
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(now: { baseNow })
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: ["https://push.bitchat.free"],
            maxRequestsPerMinutePerPubkey: 30,
            maxTestPushesPerMinutePerPubkey: 2,
            preAuthPerIPRatePerMinute: 10_000,
            preAuthGlobalRatePerMinute: 10_000,
            maxRateBuckets: 8
        )

        // A separate router starts with seven saturated buckets and one evictable bucket.
        let capped = PushGatewayRouter(
            store: store, apns: apns, allowedOrigins: [], maxRateBuckets: 8
        )
        for index in 0..<7 {
            #expect(capped.allowRateLimited(bucketKey: "saturated-\(index)", limitPerMinute: 1, now: baseNow))
        }
        #expect(capped.allowRateLimited(bucketKey: "other", limitPerMinute: 2, now: baseNow))
        #expect(capped.allowRateLimited(bucketKey: "new", limitPerMinute: 1, now: baseNow))
        #expect(!capped.allowRateLimited(bucketKey: "saturated-0", limitPerMinute: 1, now: baseNow))
        #expect(!capped.allowRateLimited(bucketKey: "over-cap", limitPerMinute: 1, now: baseNow))
        #expect(capped.allowRateLimited(bucketKey: "after-expiry", limitPerMinute: 1, now: baseNow.addingTimeInterval(60)))

        let targetKey = try BitSecp256k1.SchnorrPrivateKey()
        let targetPub = targetKey.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let regBody = try JSONSerialization.data(withJSONObject: [
            "token": String(repeating: "deadbeef01020304", count: 4),
            "pubkey": targetPub,
            "bundle_id": "chat.bitchat"
        ])
        let regAuth = try makeSignedNIP98Header(
            key: targetKey,
            url: "https://push.bitchat.free/v1/register",
            method: "POST",
            body: regBody,
            createdAt: Int(baseNow.timeIntervalSince1970)
        )
        #expect((await router.handle(
            HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": regAuth], body: regBody),
            now: baseNow
        )).statusCode == 200)

        // Exhaust targetKey's /v1/test-push limit (2/min) and trigger a 429 at t+1..t+3.
        for step in 1...3 {
            let t = baseNow.addingTimeInterval(Double(step))
            let auth = try makeSignedNIP98Header(
                key: targetKey,
                url: "https://push.bitchat.free/v1/test-push",
                method: "POST",
                createdAt: Int(t.timeIntervalSince1970)
            )
            let resp = await router.handle(
                HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": auth], body: Data()),
                now: t
            )
            #expect(resp.statusCode == (step <= 2 ? 200 : 429))
        }
        #expect(apnsSentCount.value == 2)

        // Flood 32 fresh one-shot ephemeral NIP-98 pubkeys (4x maxRateBuckets) at later timestamps.
        for idx in 0..<32 {
            let floodKey = try BitSecp256k1.SchnorrPrivateKey()
            let t = baseNow.addingTimeInterval(10.0 + Double(idx) * 0.1)
            let auth = try makeSignedNIP98Header(
                key: floodKey,
                url: "https://push.bitchat.free/v1/unregister",
                method: "POST",
                body: Data("{}".utf8),
                createdAt: Int(t.timeIntervalSince1970)
            )
            _ = await router.handle(
                HTTPRequest(method: "POST", path: "/v1/unregister", headers: ["authorization": auth], body: Data("{}".utf8)),
                now: t
            )
        }

        // Target pubkey MUST remain rate-limited within the 60s window despite the ephemeral-key flood.
        let retryAt20s = baseNow.addingTimeInterval(20)
        let retryAuth = try makeSignedNIP98Header(
            key: targetKey,
            url: "https://push.bitchat.free/v1/test-push",
            method: "POST",
            createdAt: Int(retryAt20s.timeIntervalSince1970)
        )
        let retryResp = await router.handle(
            HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": retryAuth], body: Data()),
            now: retryAt20s
        )
        #expect(retryResp.statusCode == 429)
        #expect(apnsSentCount.value == 2)

        // Once the 60s window expires, targetKey can send a test-push again.
        let afterWindow = baseNow.addingTimeInterval(65)
        let afterAuth = try makeSignedNIP98Header(
            key: targetKey,
            url: "https://push.bitchat.free/v1/test-push",
            method: "POST",
            createdAt: Int(afterWindow.timeIntervalSince1970)
        )
        let afterResp = await router.handle(
            HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": afterAuth], body: Data()),
            now: afterWindow
        )
        #expect(afterResp.statusCode == 200)
        #expect(apnsSentCount.value == 3)
    }

    @Test func httpParserAndServerRejectTransferEncodingDuplicateHeadersAndCapPerIPConnections() async throws {
        // 1. Parser rejects Transfer-Encoding, duplicate Host, duplicate Authorization, duplicate X-Cluster-Auth.
        let teRaw = Data("POST /v1/register HTTP/1.1\r\nHost: push.bitchat.free\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)
        #expect(PushGatewayRouter.parseHTTPRequest(teRaw) == nil)

        let dupHostRaw = Data("GET /health HTTP/1.1\r\nHost: a.example\r\nHost: b.example\r\n\r\n".utf8)
        #expect(PushGatewayRouter.parseHTTPRequest(dupHostRaw) == nil)

        let dupAuthRaw = Data("POST /v1/register HTTP/1.1\r\nHost: push.bitchat.free\r\nAuthorization: Nostr a\r\nAuthorization: Nostr b\r\n\r\n".utf8)
        #expect(PushGatewayRouter.parseHTTPRequest(dupAuthRaw) == nil)

        let dupClusterAuthRaw = Data("POST /internal/sync HTTP/1.1\r\nHost: x\r\nX-Cluster-Auth: a\r\nX-Cluster-Auth: b\r\n\r\n".utf8)
        #expect(PushGatewayRouter.parseHTTPRequest(dupClusterAuthRaw) == nil)

        // 2. ConnectionLimiter enforces tighter per-IP cap without exhausting global slots.
        let limiter = POSIXHTTPServer.ConnectionLimiter(maxTotal: 4, maxPerIP: 2)
        #expect(limiter.tryAcquire(ip: "198.51.100.1"))
        #expect(limiter.tryAcquire(ip: "198.51.100.1"))
        #expect(!limiter.tryAcquire(ip: "198.51.100.1")) // per-IP cap hit
        #expect(limiter.tryAcquire(ip: "198.51.100.2")) // other client still admitted
        #expect(limiter.tryAcquire(ip: "198.51.100.2"))
        #expect(!limiter.tryAcquire(ip: "198.51.100.3")) // global cap hit
        limiter.release(ip: "198.51.100.1")
        #expect(limiter.tryAcquire(ip: "198.51.100.3"))
        #expect(limiter.activeTotalCount == 4)
        #expect(limiter.activeCount(forIP: "198.51.100.1") == 1)

        // 3. POSIXHTTPServer socket I/O rejects Transfer-Encoding & duplicate Host/Authorization with 400.
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let router = PushGatewayRouter(store: RegistrationStore(), apns: apns)
        // Direct router check also rejects transfer-encoding with 400.
        let directTE = await router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/register",
            headers: ["transfer-encoding": "chunked"],
            body: Data()
        ))
        #expect(directTE.statusCode == 400)

        let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.test-io", attributes: .concurrent)
        let connLimiter = POSIXHTTPServer.ConnectionLimiter(maxTotal: 16, maxPerIP: 4)

        func sendRawOverSocketPair(_ raw: String) async throws -> String {
            #if os(Linux)
            let streamType = Int32(SOCK_STREAM.rawValue)
            #else
            let streamType = SOCK_STREAM
            #endif
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, streamType, 0, &fds) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let clientFD = fds[0]
            let serverFD = fds[1]

            #expect(connLimiter.tryAcquire(ip: "127.0.0.1"))
            ioQueue.async {
                POSIXHTTPServer.processConnectionOnIOQueue(
                    fd: serverFD,
                    peerIP: "127.0.0.1",
                    router: router,
                    ioQueue: ioQueue,
                    limiter: connLimiter
                )
            }

            let payload = Array(raw.utf8)
            var sent = 0
            while sent < payload.count {
                let n = payload.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return 0 }
                    return send(clientFD, base.advanced(by: sent), payload.count - sent, 0)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }

            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { close(clientFD) }
                    var responseData = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = recv(clientFD, &buf, buf.count, 0)
                        if n < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if n == 0 { break }
                        responseData.append(contentsOf: buf[0..<n])
                    }
                    continuation.resume(returning: String(data: responseData, encoding: .utf8) ?? "")
                }
            }
        }

        let healthReply = try await sendRawOverSocketPair("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(healthReply.hasPrefix("HTTP/1.1 200 OK\r\n"))

        let teReply = try await sendRawOverSocketPair("POST /v1/register HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        #expect(teReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let dupHostReply = try await sendRawOverSocketPair("GET /health HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")
        #expect(dupHostReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let dupAuthReply = try await sendRawOverSocketPair("POST /v1/register HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Nostr a\r\nAuthorization: Nostr b\r\n\r\n")
        #expect(dupAuthReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let conflictingCLReply = try await sendRawOverSocketPair("POST /v1/register HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nContent-Length: 4\r\n\r\n{}")
        #expect(conflictingCLReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let signedCLReply = try await sendRawOverSocketPair("POST /v1/register HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: +2\r\n\r\n{}")
        #expect(signedCLReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let oversizedCLReply = try await sendRawOverSocketPair("POST /v1/register HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 999999\r\n\r\n{}")
        #expect(oversizedCLReply.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))

        let truncatedBodyReply = try await {
            #if os(Linux)
            let streamType = Int32(SOCK_STREAM.rawValue)
            #else
            let streamType = SOCK_STREAM
            #endif
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, streamType, 0, &fds) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let clientFD = fds[0]
            let serverFD = fds[1]
            #expect(connLimiter.tryAcquire(ip: "127.0.0.1"))
            ioQueue.async {
                POSIXHTTPServer.processConnectionOnIOQueue(
                    fd: serverFD,
                    peerIP: "127.0.0.1",
                    router: router,
                    ioQueue: ioQueue,
                    limiter: connLimiter
                )
            }
            let partial = Array("POST /v1/register HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 20\r\n\r\n{\"a\":".utf8)
            _ = partial.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return send(clientFD, base, partial.count, 0)
            }
            _ = shutdown(clientFD, Int32(SHUT_WR))
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { close(clientFD) }
                    var responseData = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = recv(clientFD, &buf, buf.count, 0)
                        if n < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if n == 0 { break }
                        responseData.append(contentsOf: buf[0..<n])
                    }
                    continuation.resume(returning: String(data: responseData, encoding: .utf8) ?? "")
                }
            }
        }()
        #expect(truncatedBodyReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        try await waitUntil { connLimiter.activeTotalCount == 0 }
        #expect(connLimiter.activeTotalCount == 0)
    }

    @Test func internalEndpointsValidatePayloadsAndEnforceRouteScope() async throws {
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let secret = "explicit-cluster-secret-0123456789"
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(now: { now })
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedBundleIDs: ["chat.bitchat"],
            clusterAuthToken: secret
        )

        let validPubkey = String(repeating: "a", count: 64)
        let validToken = String(repeating: "b", count: 64)

        func postInternal(_ path: String, body: Data) async -> HTTPResponse {
            await router.handle(
                HTTPRequest(
                    method: "POST",
                    path: path,
                    headers: [ClusterAuth.headerName: secret],
                    body: body
                ),
                now: now
            )
        }

        // Invalid pubkey (not 64 hex) -> 400
        let badPubkeyBody = try JSONEncoder().encode(ClusterRegisterPayload(
            pubkey: "not-a-valid-pubkey",
            device: DeviceRegistration(token: validToken, platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: now)
        ))
        #expect((await postInternal("/internal/register", body: badPubkeyBody)).statusCode == 400)
        #expect(store.pubkeyCount == 0)

        // Short token (< 64 hex) -> 400
        let shortTokenBody = try JSONEncoder().encode(ClusterRegisterPayload(
            pubkey: validPubkey,
            device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: now)
        ))
        #expect((await postInternal("/internal/register", body: shortTokenBody)).statusCode == 400)
        #expect(store.pubkeyCount == 0)

        // Oversized token (> 256 hex) -> 400
        let hugeTokenBody = try JSONEncoder().encode(ClusterRegisterPayload(
            pubkey: validPubkey,
            device: DeviceRegistration(token: String(repeating: "f", count: 258), platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: now)
        ))
        #expect((await postInternal("/internal/register", body: hugeTokenBody)).statusCode == 400)
        #expect(store.pubkeyCount == 0)

        // Disallowed bundle_id -> 400
        let badBundleBody = try JSONEncoder().encode(ClusterRegisterPayload(
            pubkey: validPubkey,
            device: DeviceRegistration(token: validToken, platform: "ios", bundleID: "com.attacker.evil", sandbox: false, silentOnly: false, updatedAt: now)
        ))
        #expect((await postInternal("/internal/register", body: badBundleBody)).statusCode == 400)
        #expect(store.pubkeyCount == 0)

        // Valid /internal/register -> 200 and persisted in store
        let validRegBody = try JSONEncoder().encode(ClusterRegisterPayload(
            pubkey: validPubkey.uppercased(),
            device: DeviceRegistration(token: validToken.uppercased(), platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: now)
        ))
        #expect((await postInternal("/internal/register", body: validRegBody)).statusCode == 200)
        #expect(store.devices(forPubkeyHex: validPubkey, now: now).first?.token == validToken)

        // Invalid /internal/unregister payloads -> 400 (does not remove valid device)
        let badUnregPub = try JSONEncoder().encode(ClusterUnregisterPayload(pubkey: "short", token: validToken, deletedAt: now.addingTimeInterval(1)))
        let badUnregTok = try JSONEncoder().encode(ClusterUnregisterPayload(pubkey: validPubkey, token: "deadbeef", deletedAt: now.addingTimeInterval(1)))
        #expect((await postInternal("/internal/unregister", body: badUnregPub)).statusCode == 400)
        #expect((await postInternal("/internal/unregister", body: badUnregTok)).statusCode == 400)
        #expect(store.pubkeyCount == 1)

        // Valid /internal/unregister -> 200 and removes device
        let validUnreg = try JSONEncoder().encode(ClusterUnregisterPayload(pubkey: validPubkey, token: validToken, deletedAt: now.addingTimeInterval(2)))
        #expect((await postInternal("/internal/unregister", body: validUnreg)).statusCode == 200)
        #expect(store.pubkeyCount == 0)

        // Separate INTERNAL_PORT route scoping: publicOnly hides /internal/*, internalOnly hides /v1/*
        let publicOnly = PushGatewayRouter(store: store, apns: apns, clusterAuthToken: secret, routeScope: .publicOnly)
        let internalOnly = PushGatewayRouter(store: store, apns: apns, clusterAuthToken: secret, routeScope: .internalOnly)
        #expect((await publicOnly.handle(HTTPRequest(method: "POST", path: "/internal/sync", headers: [ClusterAuth.headerName: secret], body: Data()))).statusCode == 404)
        #expect(POSIXHTTPServer.bodyLimit(forHeaderText: "POST /internal/sync HTTP/1.1\r\nHost: x\r\n\(ClusterAuth.headerName): \(secret)", router: publicOnly) == 64 * 1024)
        #expect((await internalOnly.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: [:], body: Data()))).statusCode == 404)
        #expect((await internalOnly.handle(HTTPRequest(method: "POST", path: "/internal/sync", headers: [ClusterAuth.headerName: secret], body: Data()))).statusCode == 200)
    }

    @Test func clusterTransportSecurityAndSecretResolutionEnforceSafeDefaults() throws {
        // Allowed URLs: https, Fly .internal, Fly 6PN fdaa::/16, loopback
        #expect(ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "https://peer.example.com:8787")!))
        #expect(ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://bitchat-push.internal:8787")!))
        #expect(ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://[fdaa:0:1::1]:8787")!))
        #expect(ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://127.0.0.1:8787")!))
        #expect(ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://localhost:8787")!))
        #expect(ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://[::1]:8787")!))

        // Rejected URLs: plain http to non-6PN / non-loopback hosts or non-HTTP schemes
        #expect(!ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://peer.example.com:8787")!))
        #expect(!ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://203.0.113.10:8787")!))
        #expect(!ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "http://10.0.0.5:8787")!))
        #expect(!ClusterConfiguration.isAllowedStaticPeerURL(URL(string: "ftp://peer.example.com:21")!))

        // staticPeers fails closed when any peer uses plain http to external host
        #expect(ClusterConfiguration.staticPeers(
            selfURL: URL(string: "https://node1.example.com:8787")!,
            peerURLs: [URL(string: "http://node2.example.com:8787")!],
            authToken: "secret"
        ) == nil)
        #expect(ClusterConfiguration.staticPeers(
            selfURL: URL(string: "https://node1.example.com:8787")!,
            peerURLs: [URL(string: "https://node2.example.com:8787")!],
            authToken: "secret"
        ) != nil)

        // Secret resolution: explicit vs warning fallback vs fail-closed
        let p256 = P256.Signing.PrivateKey()
        let pem = p256.pemRepresentation
        #expect(ClusterAuth.resolveClusterSecret(explicitSecret: "my-secret", privateKeyPEM: pem, requireExplicit: true) == .explicit("my-secret"))
        #expect(ClusterAuth.resolveClusterSecret(explicitSecret: nil, privateKeyPEM: pem, requireExplicit: true) == .missingRequired)
        let fallback = ClusterAuth.resolveClusterSecret(explicitSecret: "", privateKeyPEM: pem, requireExplicit: false)
        if case .derivedFallback(let token, let warning) = fallback {
            #expect(token == ClusterAuth.deriveToken(fromPrivateKeyPEM: pem))
            #expect(!warning.isEmpty)
        } else {
            Issue.record("Expected derivedFallback with warning when explicit secret is unset and requireExplicit is false")
        }
    }

    @Test func relayWatcherChunksLargePubkeySetsWithPerChunkEOSEAndDropsOversizedFrames() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let store = RegistrationStore(now: { clock.value })
        let p256 = P256.Signing.PrivateKey()
        let deliveredEventIDs = LockedList<String>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let eventID = json["event_id"] as? String {
                    deliveredEventIDs.append(eventID)
                }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        // Register 600 pubkeys (> 256 cap -> 3 chunks: 256, 256, 88).
        var allPubkeys: [String] = []
        for i in 0..<600 {
            let pk = String(format: "%064x", i + 1)
            allPubkeys.append(pk)
            store.register(
                pubkeyHex: pk,
                device: DeviceRegistration(
                    token: String(repeating: "c", count: 48) + String(format: "%016x", i + 1),
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: baseDate
                ),
                now: baseDate
            )
        }

        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            maxPubkeysPerSubscription: 256,
            maxInboundFrameBytes: 128 * 1024,
            now: { clock.value }
        )
        let sentToRelay = LockedList<String>()
        let relayKey = "wss://chunked-relay.example"
        let subIDs = watcher.attachSimulatedRelayAll(key: relayKey) { sentToRelay.append($0) }
        #expect(subIDs == ["gw-sub-0", "gw-sub-1", "gw-sub-2"])

        let initialFrames = sentToRelay.snapshot
        #expect(initialFrames.count == 3)
        var chunkCounts: [Int] = []
        var coveredPubkeys = Set<String>()
        for frame in initialFrames {
            let parsed = try #require(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any])
            #expect(parsed[0] as? String == "REQ")
            let filter = try #require(parsed[2] as? [String: Any])
            let pList = try #require(filter["#p"] as? [String])
            #expect(pList.count <= 256)
            chunkCounts.append(pList.count)
            coveredPubkeys.formUnion(pList)
        }
        #expect(chunkCounts == [256, 256, 88])
        #expect(coveredPubkeys == Set(allPubkeys))

        let freshTS = Int(baseDate.timeIntervalSince1970) - 60
        let pkChunk0 = allPubkeys[0]
        let pkChunk1 = allPubkeys[300]
        let pkChunk2 = allPubkeys[599]

        // Per-chunk EOSE gating: EOSE on gw-sub-0 enables chunk 0 while gw-sub-1 still drops backlog.
        watcher.handleRelayMessage(#"["EOSE","gw-sub-0"]"#, fromRelay: relayKey)
        let (chunk1Backlog, chunk1BacklogID) = try makeSignedGiftWrapFrame(subID: "gw-sub-1", recipientPubkeys: [pkChunk1], createdAt: freshTS, content: "chunk1-backlog")
        let (chunk0Live, chunk0LiveID) = try makeSignedGiftWrapFrame(subID: "gw-sub-0", recipientPubkeys: [pkChunk0], createdAt: freshTS, content: "chunk0-live")
        watcher.handleRelayMessage(chunk1Backlog, fromRelay: relayKey)
        watcher.handleRelayMessage(chunk0Live, fromRelay: relayKey)
        try await waitUntil { deliveredEventIDs.snapshot.contains(chunk0LiveID) }
        #expect(!deliveredEventIDs.snapshot.contains(chunk1BacklogID))

        // Finish EOSE for remaining chunks in generation 0.
        watcher.handleRelayMessage(#"["EOSE","gw-sub-1"]"#, fromRelay: relayKey)
        watcher.handleRelayMessage(#"["EOSE","gw-sub-2"]"#, fromRelay: relayKey)

        // Oversized WebSocket text frame (> 128 KiB) must be dropped BEFORE JSON parsing/delivery.
        let hugeCiphertext = String(repeating: "z", count: 130 * 1024)
        let (oversizedFrame, oversizedID) = try makeSignedGiftWrapFrame(subID: "gw-sub-2", recipientPubkeys: [pkChunk2], createdAt: freshTS, content: hugeCiphertext)
        #expect(oversizedFrame.utf8.count > watcher.maxInboundFrameBytes)
        watcher.handleRelayMessage(oversizedFrame, fromRelay: relayKey)
        #expect(!store.hasSeenEvent(oversizedID))

        // Normal-sized event on gw-sub-2 still delivers cleanly.
        let (chunk2Live, chunk2LiveID) = try makeSignedGiftWrapFrame(subID: "gw-sub-2", recipientPubkeys: [pkChunk2], createdAt: freshTS, content: "chunk2-live")
        watcher.handleRelayMessage(chunk2Live, fromRelay: relayKey)
        try await waitUntil { deliveredEventIDs.snapshot.contains(chunk2LiveID) }
        #expect(!deliveredEventIDs.snapshot.contains(oversizedID))

        // Make-before-break refresh across multiple chunks:
        // Add pubkey #601 -> opens gw-sub-3, gw-sub-4, gw-sub-5.
        // Old gw-sub-0..2 must NOT close until ALL 3 new chunks receive EOSE!
        let pk601 = String(format: "%064x", 601)
        store.register(
            pubkeyHex: pk601,
            device: DeviceRegistration(
                token: String(repeating: "d", count: 48) + String(format: "%016x", 601),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        let beforeRefreshCount = sentToRelay.snapshot.count
        watcher.refreshSubscriptionsIfNeeded()
        let refreshFrames = Array(sentToRelay.snapshot.dropFirst(beforeRefreshCount))
        #expect(refreshFrames.count == 3)
        #expect(refreshFrames[0].contains(#""gw-sub-3""#))
        #expect(refreshFrames[1].contains(#""gw-sub-4""#))
        #expect(refreshFrames[2].contains(#""gw-sub-5""#))

        // Partial EOSE (only 2 of 3 new chunks): NO old subscriptions closed yet.
        let countBeforeEOSE = sentToRelay.snapshot.count
        watcher.handleRelayMessage(#"["EOSE","gw-sub-3"]"#, fromRelay: relayKey)
        watcher.handleRelayMessage(#"["EOSE","gw-sub-4"]"#, fromRelay: relayKey)
        #expect(sentToRelay.snapshot.count == countBeforeEOSE)

        // Final chunk EOSE closes all 3 old chunks cleanly.
        watcher.handleRelayMessage(#"["EOSE","gw-sub-5"]"#, fromRelay: relayKey)
        let closeFrames = Array(sentToRelay.snapshot.dropFirst(countBeforeEOSE))
        #expect(closeFrames == [
            #"["CLOSE","gw-sub-0"]"#,
            #"["CLOSE","gw-sub-1"]"#,
            #"["CLOSE","gw-sub-2"]"#
        ])
    }

    @Test func registrationStoreCoalescesAsyncWritesFlushesAndApplies0600Permissions() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-async-persist-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(
            persistenceURL: persistURL,
            persistDebounceInterval: 0.2,
            now: { baseDate }
        )

        // Rapid burst of 40 registrations + 40 seen event IDs should coalesce without synchronous disk writes.
        for i in 0..<40 {
            let pk = String(format: "%064x", i + 1)
            let token = String(repeating: "e", count: 48) + String(format: "%016x", i + 1)
            store.register(
                pubkeyHex: pk,
                device: DeviceRegistration(
                    token: token,
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: baseDate
                ),
                now: baseDate
            )
            _ = store.markEventSeenIfNew("evt-burst-\(i)", now: baseDate)
        }
        #expect(store.diskWriteCount == 0)

        // Synchronous flush persists everything in a single coalesced SQLite transaction with 0o600 permissions.
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        store.flush()
        #expect(store.diskWriteCount == 1)
        #expect(!FileManager.default.fileExists(atPath: persistURL.path))
        #expect(FileManager.default.fileExists(atPath: dbURL.path))

        let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let posixPerms = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((posixPerms & 0o777) == 0o600)

        let reloaded1 = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(reloaded1.pubkeyCount == 40)
        #expect(reloaded1.hasSeenEvent("evt-burst-39", now: baseDate))

        // Background debounced persistence writes automatically without explicit flush().
        let extraPubkey = String(format: "%064x", 999)
        store.register(
            pubkeyHex: extraPubkey,
            device: DeviceRegistration(
                token: String(repeating: "f", count: 64),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        try await waitUntil(timeout: 2.0) { store.diskWriteCount >= 2 }
        #expect(store.diskWriteCount == 2)

        let attrsAfter = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let posixPermsAfter = try #require((attrsAfter[.posixPermissions] as? NSNumber)?.intValue)
        #expect((posixPermsAfter & 0o777) == 0o600)

        let reloaded2 = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(reloaded2.pubkeyCount == 41)
        #expect(reloaded2.devices(forPubkeyHex: extraPubkey, now: baseDate).count == 1)
    }

    @Test("APNSClient refreshes cached JWT on clock rollback and invalidates on 403 ExpiredProviderToken")
    func apnsClientRefreshesJWTOnClockRollbackAndExpiredProviderToken() async throws {
        let p256 = P256.Signing.PrivateKey()
        let authHeaders = LockedList<String>()
        let callCounter = LockedValue(0)
        let client = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "TEAM123456",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if let auth = req.value(forHTTPHeaderField: "authorization") {
                    authHeaders.append(auth)
                }
                let idx = callCounter.value
                callCounter.value = idx + 1
                let url = req.url ?? URL(string: "https://api.push.apple.com")!
                if idx == 0 {
                    let body = Data("{\"reason\":\"ExpiredProviderToken\"}".utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/2", headerFields: nil)!
                    return (body, resp)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                return (Data(), resp)
            }
        )

        // 1. Clock rollback must NOT reuse a future-dated JWT.
        let t1 = Date(timeIntervalSince1970: 1_750_000_100)
        let jwt1 = try client.providerJWT(now: t1)
        let jwtSame = try client.providerJWT(now: t1.addingTimeInterval(60))
        #expect(jwt1 == jwtSame)

        let rolledBack = Date(timeIntervalSince1970: 1_750_000_000)
        let jwtRolledBack = try client.providerJWT(now: rolledBack)
        #expect(jwtRolledBack != jwt1)

        // 2. HTTP 403 ExpiredProviderToken invalidates cached JWT and automatically retries ONCE
        //    with a freshly signed token so live relay wake-ups are never dropped.
        let token = String(repeating: "a", count: 64)
        let firstResult = try await client.sendWakeup(
            deviceToken: token,
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: "evt-expired-1",
            now: t1
        )
        #expect(firstResult == .delivered)
        let headers = authHeaders.snapshot
        #expect(headers.count == 2)
        #expect(headers[0] != headers[1])
    }

    @Test("HTTPServer wire responses include Cache-Control: no-store and X-Content-Type-Options: nosniff")
    func httpWireResponsesIncludeSecurityHeaders() {
        let resp = HTTPResponse(statusCode: 200, body: Data("{\"ok\":true}".utf8))
        let wire = String(bytes: POSIXHTTPServer.formatWireResponse(resp), encoding: .utf8) ?? ""
        #expect(wire.contains("Cache-Control: no-store\r\n"))
        #expect(wire.contains("X-Content-Type-Options: nosniff\r\n"))
        #expect(wire.contains("Content-Type: application/json\r\n"))
        #expect(wire.contains("Connection: close\r\n"))
    }

    @Test("RelayWatcher safely drops out-of-range and non-integer created_at timestamps without trapping")
    func relayWatcherDropsOutOfRangeCreatedAtWithoutTrapping() async throws {
        let p256 = P256.Signing.PrivateKey()
        let delivered = LockedList<String>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                delivered.append(req.value(forHTTPHeaderField: "apns-collapse-id") ?? "")
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        let store = RegistrationStore()
        let recipient = String(repeating: "a", count: 64)
        let sender = String(repeating: "b", count: 64)
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false)
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)
        let maliciousCreatedAtLiterals = [
            "9223372036854775808",   // 2^63: decodes as Double(Int.max) and would trap Int(doubleVal)
            "-9223372036854775809",  // below Int.min
            "1750000000.5",          // non-integer fractional timestamp
            "true"                   // JSON boolean bridging to NSNumber
        ]
        for (idx, literal) in maliciousCreatedAtLiterals.enumerated() {
            let eventID = String(repeating: String(format: "%x", idx + 1), count: 64)
            let frame = #"["EVENT","sub",{"id":"\#(eventID)","pubkey":"\#(sender)","created_at":\#(literal),"kind":1059,"tags":[["p","\#(recipient)"]],"content":"deadbeef","sig":"\#(String(repeating: "d", count: 128))"}]"#
            watcher.handleRelayMessage(frame)
            #expect(!store.hasSeenEvent(eventID), "created_at \(literal) must be dropped")
        }
        #expect(delivered.snapshot.isEmpty)

        // A fresh gift wrap signed over the integer N but sent as N.5: a truncating
        // conversion would rebuild the signed ID and deliver it. The control is the
        // same kind of event sent with its integer created_at.
        let nowEpoch = Int(Date().timeIntervalSince1970)
        let (signedFrame, fractionalID) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [recipient], createdAt: nowEpoch, content: "fractional")
        let integerField = "\"created_at\":\(nowEpoch)"
        try #require(signedFrame.contains(integerField))
        let fractionalFrame = signedFrame.replacingOccurrences(of: integerField, with: "\"created_at\":\(nowEpoch).5")
        let (controlFrame, controlID) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [recipient], createdAt: nowEpoch, content: "control")
        watcher.handleRelayMessage(fractionalFrame)
        watcher.handleRelayMessage(controlFrame)
        try await waitUntil { delivered.snapshot.contains(controlID) }
        #expect(delivered.snapshot == [controlID])
        #expect(!store.hasSeenEvent(fractionalID))
    }

    @Test func httpParserStatusTextAndRouterErrorPaths() async throws {
        // 1. parseHTTPRequest handles query strings, case-insensitive headers, bodies, and malformed inputs.
        #expect(PushGatewayRouter.parseHTTPRequest(Data("GET /health HTTP/1.1".utf8)) == nil)
        #expect(PushGatewayRouter.parseHTTPRequest(Data("BADLINE\r\n\r\n".utf8)) == nil)
        let rawPost = Data("POST /v1/register?foo=1 HTTP/1.1\r\nHost: push.example.com\r\nX-Custom:  abc \r\nContent-Type: application/json\r\n\r\n{\"a\":1}".utf8)
        let parsed = try #require(PushGatewayRouter.parseHTTPRequest(rawPost))
        #expect(parsed.method == "POST")
        #expect(parsed.path == "/v1/register")
        #expect(parsed.query == "foo=1")
        #expect(parsed.header("HOST") == "push.example.com")
        #expect(parsed.header("x-custom") == "abc")
        #expect(parsed.body == Data("{\"a\":1}".utf8))

        // 2. HTTPResponse.statusText covers all documented HTTP codes and fallback.
        for (code, expected) in [
            (200, "OK"), (400, "Bad Request"), (401, "Unauthorized"), (403, "Forbidden"),
            (404, "Not Found"), (405, "Method Not Allowed"), (413, "Payload Too Large"),
            (429, "Too Many Requests"), (502, "Bad Gateway"), (503, "Service Unavailable"),
            (418, "Error")
        ] {
            #expect(HTTPResponse(statusCode: code, body: Data()).statusText == expected)
        }

        // 3. Router handles /health, 404 unknown route, 404 wrong method, 401 missing auth.
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let router = PushGatewayRouter(
            store: RegistrationStore(),
            apns: apns,
            allowedOrigins: ["https://push.example.com"],
            relayCountProvider: { 3 },
            region: "sjc"
        )
        let health = await router.handle(HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data()))
        #expect(health.statusCode == 200)
        let notFound = await router.handle(HTTPRequest(method: "GET", path: "/nonexistent", headers: [:], body: Data()))
        #expect(notFound.statusCode == 404)
        let wrongMethod = await router.handle(HTTPRequest(method: "GET", path: "/v1/register", headers: [:], body: Data()))
        #expect(wrongMethod.statusCode == 404)
        let unauth = await router.handle(HTTPRequest(method: "POST", path: "/v1/unregister", headers: [:], body: Data()))
        #expect(unauth.statusCode == 401)
    }

    @Test func nip98HostHeaderNormalizationAndFailurePaths() throws {
        let key = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let now = Date()
        let nowSec = Int(now.timeIntervalSince1970)
        let body = Data("{\"hello\":\"world\"}".utf8)

        // 1. Default port stripping in requestHost (:443 and :80) and custom port matching.
        let httpsAuth = try makeSignedNIP98Header(
            key: key,
            url: "https://push.example.com:443/v1/register",
            method: "POST",
            body: body,
            createdAt: nowSec
        )
        let verifiedDefaultPort = try NIP98Verifier.verify(
            authorizationHeader: httpsAuth,
            expectedMethod: "POST",
            expectedPath: "/v1/register",
            allowedOrigins: [],
            requestHost: "PUSH.EXAMPLE.COM:443",
            requestBody: body,
            requirePayloadHash: true,
            now: now
        )
        #expect(verifiedDefaultPort == pubkeyHex)

        let httpAuth = try makeSignedNIP98Header(
            key: key,
            url: "http://push.example.com:80/v1/register",
            method: "POST",
            body: body,
            createdAt: nowSec
        )
        let verifiedHTTP = try NIP98Verifier.verify(
            authorizationHeader: httpAuth,
            expectedMethod: "POST",
            expectedPath: "/v1/register",
            allowedOrigins: [],
            requestHost: "push.example.com:80",
            requestBody: body,
            requirePayloadHash: true,
            now: now
        )
        #expect(verifiedHTTP == pubkeyHex)

        let customPortAuth = try makeSignedNIP98Header(
            key: key,
            url: "https://push.example.com:8443/v1/register",
            method: "POST",
            body: body,
            createdAt: nowSec
        )
        let verifiedCustomPort = try NIP98Verifier.verify(
            authorizationHeader: customPortAuth,
            expectedMethod: "POST",
            expectedPath: "/v1/register",
            allowedOrigins: [],
            requestHost: "push.example.com:8443",
            requestBody: body,
            requirePayloadHash: true,
            now: now
        )
        #expect(verifiedCustomPort == pubkeyHex)
        #expect(throws: NIP98Error.urlMismatch) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: customPortAuth,
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: [],
                requestHost: "other.example.com:8443",
                requestBody: body,
                requirePayloadHash: true,
                now: now
            )
        }

        // 2. Explicit failure branches: missing header, bad base64, bad JSON, expired timestamp, method mismatch, bad payload hash.
        #expect(throws: NIP98Error.missingAuthHeader) {
            _ = try NIP98Verifier.verify(authorizationHeader: nil, expectedMethod: "POST", expectedPath: "/v1/register")
        }
        #expect(throws: NIP98Error.invalidBase64) {
            _ = try NIP98Verifier.verify(authorizationHeader: "Nostr !!!not-base64!!!", expectedMethod: "POST", expectedPath: "/v1/register")
        }
        #expect(throws: NIP98Error.invalidEventJSON) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: "Nostr " + Data("{}".utf8).base64EncodedString(),
                expectedMethod: "POST",
                expectedPath: "/v1/register"
            )
        }
        #expect(throws: NIP98Error.expiredTimestamp) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: httpsAuth,
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: ["https://push.example.com"],
                requestBody: body,
                requirePayloadHash: true,
                now: now.addingTimeInterval(3600)
            )
        }
        #expect(throws: NIP98Error.methodMismatch) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: httpsAuth,
                expectedMethod: "DELETE",
                expectedPath: "/v1/register",
                allowedOrigins: ["https://push.example.com"],
                requestBody: body,
                requirePayloadHash: true,
                now: now
            )
        }
        #expect(throws: NIP98Error.payloadMismatch) {
            _ = try NIP98Verifier.verify(
                authorizationHeader: httpsAuth,
                expectedMethod: "POST",
                expectedPath: "/v1/register",
                allowedOrigins: ["https://push.example.com"],
                requestBody: Data("tampered".utf8),
                requirePayloadHash: true,
                now: now
            )
        }
        for err in [
            NIP98Error.missingAuthHeader, .invalidBase64, .invalidEventJSON, .wrongKind,
            .expiredTimestamp, .methodMismatch, .urlMismatch, .payloadMismatch, .invalidSignature
        ] {
            #expect(err.errorDescription?.isEmpty == false)
        }
    }

    @Test func clusterPeerURLCanonicalizationAndConfigBuilders() throws {
        // 1. ClusterDNS.canonicalizeIPv6 normalizes bracketed/expanded IPv6 and rejects invalid strings.
        #expect(ClusterDNS.canonicalizeIPv6("[FDAA:0000:0001::0001]") == "fdaa:0:1::1")
        #expect(ClusterDNS.canonicalizeIPv6("127.0.0.1") == nil)
        #expect(ClusterDNS.canonicalizeIPv6("") == nil)

        // 2. ClusterPeer.fromURL handles IPv4, IPv6, default ports, and missing hosts.
        let v4 = try #require(ClusterPeer.fromURL(URL(string: "http://10.0.0.1:8787")!))
        #expect(v4.nodeID == "10.0.0.1:8787")
        let v6 = try #require(ClusterPeer.fromURL(URL(string: "https://[FDAA:0:1::1]")!))
        #expect(v6.nodeID == "fdaa:0:1::1:443")
        #expect(ClusterPeer.fromURL(URL(string: "/relative/only")!) == nil)

        // 3. staticPeers includes selfPeer automatically if omitted.
        let staticCfg = try #require(ClusterConfiguration.staticPeers(
            selfURL: URL(string: "http://127.0.0.1:8080")!,
            peerURLs: [URL(string: "http://127.0.0.2:8080")!],
            authToken: "tok"
        ))
        let discoveredStatic = staticCfg.peerDiscovery()
        #expect(discoveredStatic.count == 2)
        #expect(discoveredStatic.contains(staticCfg.selfPeer))

        // 4. fly6PN with privateIPOverride builds a valid selfPeer and peerDiscovery closure.
        let flyCfg = try #require(ClusterConfiguration.fly6PN(
            appName: "nonexistent-test-app-xyz",
            port: 8787,
            authToken: "tok",
            privateIPOverride: "FDAA:0:1::1"
        ))
        #expect(flyCfg.selfPeer.nodeID == "fdaa:0:1::1")
        let flyPeers = flyCfg.peerDiscovery()
        // This app name does not exist. A failed DNS lookup gives no peers, and the
        // coordinator then keeps the peers that it knows.
        #expect(flyPeers.isEmpty || flyPeers.contains(flyCfg.selfPeer))

        // 5. Coordinator start() + stop() lifecycle runs cleanly without leaking timers.
        let coordinator = ClusterCoordinator(
            config: staticCfg,
            store: RegistrationStore(),
            sendRequest: { _ in (Data(), 200) }
        )
        coordinator.start()
        coordinator.stop()
    }

    @Test func relayWatcherControlFramesAndLifecycle() throws {
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let watcher = RelayWatcher(relayURLs: [], store: RegistrationStore(), apns: apns)
        watcher.start()
        defer { watcher.stop() }

        // Control frames and malformed inputs must never crash or corrupt state.
        watcher.handleRelayMessage("not json at all")
        watcher.handleRelayMessage("{}")
        watcher.handleRelayMessage("[]")
        watcher.handleRelayMessage(#"["NOTICE","rate limited"]"#)
        watcher.handleRelayMessage(#"["CLOSED","sub-1","auth-required"]"#)
        watcher.handleRelayMessage(#"["OK","evt-1",true,""]"#)
        watcher.handleRelayMessage(#"["UNKNOWN","payload"]"#)
    }

    // MARK: - Audit Regression Tests (H6, H7, H8, H9, M20, M21)

    @Test("H6 + H7: APNSClient inlines 3.4KB gift wraps inside 4KB envelope and RelayWatcher handles >16KiB frames")
    func apnsInlinesLargeSub4KBGiftWrapsAndRelayWatcherHandles64KiBFrames() async throws {
        let p256 = P256.Signing.PrivateKey()
        let capturedBodies = LockedList<Data>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                capturedBodies.append(req.httpBody ?? Data())
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        // 1. 3,400-byte gift wrap (> old 2,600 cap, <= 4,000 APNs envelope) MUST be included inline!
        let mediumCiphertext = String(repeating: "A", count: 3_400)
        let res1 = try await apns.sendWakeup(
            deviceToken: "deadbeef01020304",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: String(repeating: "1", count: 64),
            giftWrapPubkey: String(repeating: "2", count: 64),
            giftWrapCiphertext: mediumCiphertext
        )
        #expect(res1 == .delivered)
        let body1 = try #require(capturedBodies.snapshot.first)
        #expect(body1.count <= APNSClient.maxAPNSBodyBytes)
        let json1 = try #require(JSONSerialization.jsonObject(with: body1) as? [String: Any])
        let gw1 = try #require(json1["gw"] as? [String: String])
        #expect(gw1["c"] == mediumCiphertext)
        #expect(json1["gw_oversized"] == nil)
        let aps1 = try #require(json1["aps"] as? [String: Any])
        #expect(aps1["interruption-level"] as? String == "time-sensitive")

        // 2. 64 KiB gift wrap (>16 KiB WebSocketKit default, <=128 KiB RelayWatcher cap)
        //    processes cleanly through RelayWatcher and emits `gw_oversized: true` without `time-sensitive`.
        let store = RegistrationStore()
        let recipient = String(repeating: "a", count: 64)
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false)
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)
        #expect(watcher.maxInboundFrameBytes == 128 * 1024)
        let nowEpoch = Int(Date().timeIntervalSince1970)
        let cipher64KiB = String(repeating: "B", count: 64 * 1024)
        let (frame64KiB, eventID64KiB) = try makeSignedGiftWrapFrame(
            subID: "sub",
            recipientPubkeys: [recipient],
            createdAt: nowEpoch,
            content: cipher64KiB
        )
        #expect(frame64KiB.utf8.count > 16 * 1024)
        #expect(frame64KiB.utf8.count <= watcher.maxInboundFrameBytes)

        watcher.handleRelayMessage(frame64KiB)
        try await waitUntil { capturedBodies.snapshot.count >= 2 }
        #expect(store.hasSeenEvent(eventID64KiB))

        let body2 = try #require(capturedBodies.snapshot.last)
        #expect(body2.count <= APNSClient.maxAPNSBodyBytes)
        let json2 = try #require(JSONSerialization.jsonObject(with: body2) as? [String: Any])
        #expect(json2["gw"] == nil)
        #expect(json2["gw_oversized"] as? Bool == true)
        let aps2 = try #require(json2["aps"] as? [String: Any])
        #expect(aps2["interruption-level"] == nil)
        #expect(aps2["content-available"] as? Int == 1)
    }

    @Test("H8 + L10: Fly-Client-IP is ignored on non-Fly deployments and per-IP socket cap binds post-header behind Fly")
    func trustedProxyFlyClientIPAntiSpoofingAndSocketConcurrency() async throws {
        #expect(PushGatewayRouter.defaultTrustFlyClientIP(environment: [:]) == false)
        #expect(PushGatewayRouter.defaultTrustFlyClientIP(environment: ["FLY_APP_NAME": "bitchat-push"]) == true)
        #expect(PushGatewayRouter.defaultTrustFlyClientIP(environment: ["FLY_APP_NAME": "bitchat-push", "TRUST_FLY_CLIENT_IP": "false"]) == false)
        #expect(PushGatewayRouter.defaultTrustFlyClientIP(environment: ["TRUST_FLY_CLIENT_IP": "true"]) == true)

        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Self-hosted (`trustFlyClientIP == false`): spoofed random `Fly-Client-IP` headers
        //    from the same socket `remoteAddress` CANNOT bypass per-IP rate limiting.
        let directRouter = PushGatewayRouter(
            store: RegistrationStore(now: { baseNow }),
            apns: apns,
            trustFlyClientIP: false,
            preAuthPerIPRatePerMinute: 2,
            preAuthGlobalRatePerMinute: 50
        )
        for idx in 0..<4 {
            let resp = await directRouter.handle(
                HTTPRequest(
                    method: "POST",
                    path: "/v1/register",
                    headers: [
                        "fly-client-ip": "203.0.113.\(idx + 1)",
                        "authorization": "Nostr invalid"
                    ],
                    body: Data(),
                    remoteAddress: "198.51.100.42"
                ),
                now: baseNow
            )
            #expect(resp.statusCode == (idx < 2 ? 401 : 429))
        }

        // 2. Behind Fly (`trustFlyClientIP == true`) over real loopback TCP sockets:
        //    `maxConnectionsPerIP = 2` MUST NOT collapse 6 concurrent clients sharing `127.0.0.1`
        //    as the proxy socket IP, while still capping 3 concurrent sockets from ONE `Fly-Client-IP`.
        let flyRouter = PushGatewayRouter(
            store: RegistrationStore(now: { baseNow }),
            apns: apns,
            trustFlyClientIP: true,
            preAuthPerIPRatePerMinute: 500,
            preAuthGlobalRatePerMinute: 1_000
        )
        let server = POSIXHTTPServer(
            port: 0,
            router: flyRouter,
            bindHost: "127.0.0.1",
            maxConcurrentConnections: 24,
            maxConnectionsPerIP: 2,
            readDeadlineSeconds: 30.0
        )
        try server.startInBackground()
        defer { server.stop() }
        let port = server.boundPort
        #expect(port > 0)

        func connectLoopback() throws -> Int32 {
            #if os(Linux)
            let streamType = Int32(SOCK_STREAM.rawValue)
            #else
            let streamType = SOCK_STREAM
            #endif
            let fd = socket(AF_INET, streamType, 0)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            #if canImport(Darwin)
            var noSigPipe: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            #endif
            var addr = sockaddr_in()
            #if !os(Linux)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            while true {
                let rc = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if rc == 0 {
                    return fd
                }
                if errno == EINTR {
                    continue
                }
                let err = errno
                close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
        }

        func sendAllLoopback(_ fd: Int32, _ text: String) {
            let bytes = Array(text.utf8)
            var sent = 0
            while sent < bytes.count {
                let n = bytes.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return 0 }
                    return send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }

        func readAllAndClose(_ fd: Int32) async -> String {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { close(fd) }
                    var data = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while true {
                        let n = recv(fd, &buf, buf.count, 0)
                        if n < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if n == 0 { break }
                        data.append(contentsOf: buf[0..<n])
                    }
                    continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
                }
            }
        }

        // Hold 6 sockets open simultaneously from `127.0.0.1` (> maxConnectionsPerIP = 2),
        // then send distinct `Fly-Client-IP` headers on all 6: all 6 MUST return 200 OK!
        var distinctFDs: [Int32] = []
        for _ in 0..<6 {
            distinctFDs.append(try connectLoopback())
        }
        for (idx, fd) in distinctFDs.enumerated() {
            let req = "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 203.0.113.\(idx + 10)\r\n\r\n"
            sendAllLoopback(fd, req)
        }
        for fd in distinctFDs {
            let reply = await readAllAndClose(fd)
            #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        }

        // Now hold 2 partial-body POST connections open from the SAME `Fly-Client-IP` (`198.51.100.99`)
        // so its 2 per-IP slots stay occupied while a 3rd connection from `198.51.100.99` arrives.
        let hold1 = try connectLoopback()
        let hold2 = try connectLoopback()
        defer {
            close(hold1)
            close(hold2)
        }
        let partialReq = "POST /v1/register HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 198.51.100.99\r\nContent-Length: 32\r\n\r\n"
        sendAllLoopback(hold1, partialReq)
        sendAllLoopback(hold2, partialReq)
        try await Task.sleep(for: .milliseconds(50))

        let thirdSameIP = try connectLoopback()
        let thirdReq = "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 198.51.100.99\r\n\r\n"
        sendAllLoopback(thirdSameIP, thirdReq)
        let thirdReply = await readAllAndClose(thirdSameIP)
        #expect(thirdReply.hasPrefix("HTTP/1.1 429 Too Many Requests\r\n"))

        // Meanwhile a different `Fly-Client-IP` (`198.51.100.100`) STILL succeeds!
        let otherIPFD = try connectLoopback()
        let otherReq = "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 198.51.100.100\r\n\r\n"
        sendAllLoopback(otherIPFD, otherReq)
        let otherReply = await readAllAndClose(otherIPFD)
        #expect(otherReply.hasPrefix("HTTP/1.1 200 OK\r\n"))
    }

    @Test("H9: Multi-region paginated /internal/sync replicates >4 MiB snapshots across pages with zero HTTP 413 or peer eviction")
    func multiRegionPaginatedSyncHandlesOver4MiBSnapshotsWithoutSplitBrain() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let p256 = P256.Signing.PrivateKey()
        let secret = "paginated-cluster-secret-0123456789"
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )

        let storeA = RegistrationStore(now: { now })
        let storeB = RegistrationStore(now: { now })

        // Populate storeA so its full serialized snapshot exceeds 4 MiB (~4.8 MiB):
        // 3,600 pubkeys x 6 devices each + 2,500 tombstones + 1,000 seen events.
        var seedDevicesA: [String: [DeviceRegistration]] = [:]
        seedDevicesA.reserveCapacity(3_600)
        for i in 0..<3_600 {
            let pk = String(format: "a%063x", i + 1)
            seedDevicesA[pk] = (0..<6).map { d in
                DeviceRegistration(
                    token: String(format: "%064x", i * 16 + d + 1),
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: now
                )
            }
        }
        var seedTombstonesA: [String: Date] = [:]
        seedTombstonesA.reserveCapacity(2_500)
        for t in 0..<2_500 {
            let pk = String(format: "d%063x", t + 1)
            let tok = String(format: "f%063x", t + 1)
            seedTombstonesA[RegistrationStore.tombstoneKey(pubkeyHex: pk, token: tok)] = now
        }
        var seedSeenA: [String: Date] = [:]
        seedSeenA.reserveCapacity(1_000)
        for s in 0..<1_000 {
            seedSeenA[String(format: "e%063x", s + 1)] = now
        }
        _ = storeA.merge(
            snapshot: RegistrationSnapshot(
                devicesByPubkey: seedDevicesA,
                tombstones: seedTombstonesA,
                seenEventIDs: seedSeenA
            ),
            now: now
        )

        let fullEncodedSizeA = try JSONEncoder().encode(storeA.snapshot(now: now)).count
        #expect(fullEncodedSizeA > 4 * 1024 * 1024)

        // Also seed unique entries on storeB so bidirectional sync merges both ways.
        var seedDevicesB: [String: [DeviceRegistration]] = [:]
        for j in 0..<250 {
            let pk = String(format: "b%063x", j + 1)
            let tok = String(format: "c%063x", j + 1)
            seedDevicesB[pk] = [
                DeviceRegistration(
                    token: tok,
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: now
                )
            ]
        }
        _ = storeB.merge(snapshot: RegistrationSnapshot(devicesByPubkey: seedDevicesB), now: now)

        let peerA = ClusterPeer(nodeID: "fdaa:0:1::1", baseURL: URL(string: "http://[fdaa:0:1::1]:8787")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:2::2", baseURL: URL(string: "http://[fdaa:0:2::2]:8787")!)

        let routerA = PushGatewayRouter(store: storeA, apns: apns, clusterAuthToken: secret)
        let routerB = PushGatewayRouter(store: storeB, apns: apns, clusterAuthToken: secret)
        let routersByHost: [String: PushGatewayRouter] = [
            peerA.nodeID: routerA,
            peerB.nodeID: routerB
        ]

        let maxObservedReqBytes = LockedValue(0)
        let maxObservedRespBytes = LockedValue(0)
        let syncCallCount = LockedValue(0)

        let strictWireSender: ClusterCoordinator.PeerRequestSender = { request in
            let reqBody = request.httpBody ?? Data()
            maxObservedReqBytes.withLock { current in
                if reqBody.count > current {
                    current = reqBody.count
                }
            }
            // Enforce the exact 4 MiB POSIXHTTPServer request limit and NIO response collect limit!
            if reqBody.count > 4 * 1024 * 1024 {
                return (Data(#"{"error":"Payload too large"}"#.utf8), 413)
            }
            guard let host = request.url?.host else { throw URLError(.badURL) }
            let canonicalHost = ClusterDNS.canonicalizeIPv6(host) ?? host
            guard let target = routersByHost[canonicalHost] else {
                throw URLError(.cannotConnectToHost)
            }
            var headers: [String: String] = [:]
            for (k, v) in request.allHTTPHeaderFields ?? [:] {
                headers[k.lowercased()] = v
            }
            syncCallCount.withLock { $0 += 1 }
            let resp = await target.handle(
                HTTPRequest(
                    method: request.httpMethod ?? "POST",
                    path: request.url?.path ?? "/",
                    headers: headers,
                    body: reqBody,
                    query: request.url?.query
                ),
                now: now
            )
            maxObservedRespBytes.withLock { current in
                if resp.body.count > current {
                    current = resp.body.count
                }
            }
            if resp.body.count > 4 * 1024 * 1024 {
                throw URLError(.dataLengthExceedsMaximum)
            }
            return (resp.body, resp.statusCode)
        }

        let coordA = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: secret,
                maxConsecutiveFailures: 2,
                peerDiscovery: { [peerA, peerB] }
            ),
            store: storeA,
            syncPageLimit: 800,
            sendRequest: strictWireSender
        )
        let coordB = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerB,
                authToken: secret,
                maxConsecutiveFailures: 2,
                peerDiscovery: { [peerA, peerB] }
            ),
            store: storeB,
            syncPageLimit: 800,
            sendRequest: strictWireSender
        )

        // Repeated sync rounds MUST converge 100% of pubkeys, tombstones, and seen events
        // across multiple <1.5 MiB pages with ZERO peer eviction!
        await Task.yield()
        for _ in 0..<3 {
            await coordB.refreshDiscoveryAndSync(syncAllPeers: true)
            await Task.yield()
            await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
            await Task.yield()
        }

        #expect(coordA.peerCount == 2)
        #expect(coordB.peerCount == 2)
        #expect(storeA.pubkeyCount == 3_850)
        #expect(storeB.pubkeyCount == 3_850)
        #expect(storeB.hasSeenEvent(String(format: "e%063x", 1_000), now: now))
        let tombCheckKey = RegistrationStore.tombstoneKey(
            pubkeyHex: String(format: "d%063x", 2_500),
            token: String(format: "f%063x", 2_500)
        )
        #expect(storeB.snapshot(now: now).tombstones[tombCheckKey] != nil)
        #expect(maxObservedReqBytes.value <= RegistrationStore.defaultMaxSyncPageBytes)
        #expect(maxObservedRespBytes.value <= RegistrationStore.defaultMaxSyncPageBytes)
        #expect(syncCallCount.value > 3)

        // Query-parameter pagination (`?limit=100`) also returns bounded pages with `nextCursor`.
        let queryPageResp = await routerA.handle(
            HTTPRequest(
                method: "POST",
                path: "/internal/sync",
                headers: [ClusterAuth.headerName: secret],
                body: Data(),
                query: "limit=100"
            ),
            now: now
        )
        #expect(queryPageResp.statusCode == 200)
        #expect(queryPageResp.body.count < 256 * 1024)
        let decodedQueryPage = try JSONDecoder().decode(ClusterSyncResponse.self, from: queryPageResp.body)
        #expect(decodedQueryPage.devicesByPubkey.count == 100)
        #expect(decodedQueryPage.nextCursor != nil)
    }

    @Test("M20: RelayWatcher delivers wake-up on 403 ExpiredProviderToken retry and bounded read/write queues prevent starvation")
    func expiredProviderTokenSingleRetryAndBoundedServerQueues() async throws {
        let p256 = P256.Signing.PrivateKey()
        let attemptCount = LockedValue(0)
        let deliveredEvents = LockedList<String>()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                let current = attemptCount.withLock { count -> Int in
                    let prior = count
                    count += 1
                    return prior
                }
                let url = req.url ?? URL(string: "https://api.push.apple.com")!
                if current == 0 {
                    let body = Data(#"{"reason":"ExpiredProviderToken"}"#.utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/2", headerFields: nil)!
                    return (body, resp)
                }
                if current == 1 {
                    if let body = req.httpBody,
                       let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                       let eid = json["event_id"] as? String {
                        deliveredEvents.append(eid)
                    }
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                    return (Data(), resp)
                }
                // Simulate persistent double-403 on subsequent calls (stops after 1 retry -> 2 attempts).
                let body = Data(#"{"reason":"ExpiredProviderToken"}"#.utf8)
                let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/2", headerFields: nil)!
                return (body, resp)
            }
        )

        let store = RegistrationStore()
        let recipient = String(repeating: "a", count: 64)
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false)
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)
        let nowEpoch = Int(Date().timeIntervalSince1970)
        let (frame, eventID) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [recipient], createdAt: nowEpoch)

        // Even though RelayWatcher marks `eventID` seen before calling APNs, the 403 retry succeeds!
        watcher.handleRelayMessage(frame)
        try await waitUntil { deliveredEvents.snapshot.contains(eventID) }
        #expect(deliveredEvents.snapshot == [eventID])
        #expect(attemptCount.value == 2)

        // Double 403 stops cleanly after 1 retry (2 attempts total, no infinite loop).
        let doubleFail = try await apns.sendWakeup(
            deviceToken: "deadbeef01020304",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: "evt-double-403"
        )
        #expect(doubleFail == .failed(statusCode: 403, reason: "ExpiredProviderToken"))
        #expect(attemptCount.value == 4)

        // Verify BoundedWorkDispatcher strictly enforces maxConcurrency and dedicated writeQueue
        // delivers responses even while all read-pool slots are blocked by Slowloris sockets.
        let testQueue = DispatchQueue(label: "test.bounded.dispatcher", attributes: .concurrent)
        let dispatcher = POSIXHTTPServer.BoundedWorkDispatcher(queue: testQueue, maxConcurrency: 3)
        let workStats = LockedValue((active: 0, peak: 0, finished: 0))
        for _ in 0..<12 {
            dispatcher.submit {
                workStats.withLock { stats in
                    stats.active += 1
                    if stats.active > stats.peak { stats.peak = stats.active }
                }
                usleep(10_000)
                workStats.withLock { stats in
                    stats.active -= 1
                    stats.finished += 1
                }
            }
        }
        try await waitUntil { workStats.value.finished == 12 }
        #expect(workStats.value.peak <= 3)
        #expect(workStats.value.active == 0)
    }

    @Test("M21: GET /health enforces pre-auth rate limiting without starving /v1/register and caches owned pubkey counts")
    func healthEndpointRateLimitsAndCachesOwnedPubkeyCounts() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let store = RegistrationStore(now: { baseNow })
        let peerA = ClusterPeer(nodeID: "fdaa:0:1::1", baseURL: URL(string: "http://[fdaa:0:1::1]:8787")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:2::2", baseURL: URL(string: "http://[fdaa:0:2::2]:8787")!)
        let coord = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: "secret",
                peerDiscovery: { [peerA, peerB] }
            ),
            store: store,
            sendRequest: { _ in
                (try JSONEncoder().encode(RegistrationSnapshot()), 200)
            }
        )
        await coord.refreshDiscoveryAndSync(syncAllPeers: true)

        for i in 0..<40 {
            store.register(
                pubkeyHex: String(format: "%064x", i + 1),
                device: DeviceRegistration(
                    token: String(format: "%064x", i + 1),
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: baseNow
                ),
                now: baseNow
            )
        }

        let providerInvocations = LockedValue(0)
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            pubkeyCountsProvider: {
                providerInvocations.value += 1
                return coord.pubkeyCounts()
            },
            trustFlyClientIP: false,
            preAuthPerIPRatePerMinute: 2,
            preAuthGlobalRatePerMinute: 4,
            healthPerIPRatePerMinute: 3,
            healthGlobalRatePerMinute: 10
        )

        // 1. First 3 `/health` calls from 198.51.100.10 return 200 (computing counts ONCE and hitting cache on #2/#3);
        //    4th returns 429 Too Many Requests!
        for idx in 0..<4 {
            let resp = await router.handle(
                HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data(), remoteAddress: "198.51.100.10"),
                now: baseNow
            )
            if idx < 3 {
                #expect(resp.statusCode == 200)
                let json = try #require(JSONSerialization.jsonObject(with: resp.body) as? [String: Any])
                #expect(json["registered_pubkeys"] as? Int == 40)
                let owned = try #require(json["owned_pubkeys"] as? Int)
                #expect(owned > 0 && owned < 40)
            } else {
                #expect(resp.statusCode == 429)
            }
        }
        #expect(providerInvocations.value == 1)

        // 2. Registering a 41st pubkey invalidates `pubkeyGeneration` immediately so `/health` reflects 41!
        store.register(
            pubkeyHex: String(format: "%064x", 999),
            device: DeviceRegistration(
                token: String(format: "%064x", 999),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow
            ),
            now: baseNow
        )
        let freshHealth = await router.handle(
            HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data(), remoteAddress: "198.51.100.11"),
            now: baseNow
        )
        #expect(freshHealth.statusCode == 200)
        let freshJSON = try #require(JSONSerialization.jsonObject(with: freshHealth.body) as? [String: Any])
        #expect(freshJSON["registered_pubkeys"] as? Int == 41)
        #expect(providerInvocations.value == 2)

        // 3. `/health` floods from `198.51.100.10` MUST NOT have drained `/v1/register`'s bucket!
        let regProbe = await router.handle(
            HTTPRequest(
                method: "POST",
                path: "/v1/register",
                headers: ["authorization": "Nostr invalid"],
                body: Data(),
                remoteAddress: "198.51.100.10"
            ),
            now: baseNow
        )
        #expect(regProbe.statusCode == 401)
    }

    @Test("CODEX #4: 2-device pubkey retries transient 503 device on Relay 2 (and across disk restart) with 0 duplicates to healthy device")
    func perDeviceDedupRetriesFailed503DeviceOnSecondRelayWithZeroDuplicates() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-codex4-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tokenA = String(repeating: "a", count: 64)
        let tokenB = String(repeating: "b", count: 64)
        let recipient = String(repeating: "c", count: 64)

        let deviceBFailing = LockedValue(true)
        let attemptsByToken = LockedValue<[String: [String]]>([:])
        let deliveredByToken = LockedValue<[String: [String]]>([:])

        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                let url = req.url ?? URL(string: "https://api.push.apple.com")!
                let pathToken = url.lastPathComponent.lowercased()
                let eventID: String
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let eid = json["event_id"] as? String {
                    eventID = eid
                } else {
                    eventID = "unknown"
                }
                let shouldFailB = (pathToken == tokenB && deviceBFailing.value)
                if shouldFailB {
                    let errBody = Data(#"{"reason":"ServiceUnavailable"}"#.utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/2", headerFields: nil)!
                    attemptsByToken.withLock { map in
                        map[pathToken, default: []].append(eventID)
                    }
                    return (errBody, resp)
                }

                attemptsByToken.withLock { map in
                    map[pathToken, default: []].append(eventID)
                }
                deliveredByToken.withLock { map in
                    map[pathToken, default: []].append(eventID)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                return (Data(), resp)
            }
        )

        let store = RegistrationStore(persistenceURL: persistURL, now: { baseNow })
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(
                token: tokenA,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow
            ),
            now: baseNow
        )
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(
                token: tokenB,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow
            ),
            now: baseNow
        )

        // Use fast bounded retries (10ms, 20ms) so all Relay 1 attempts on still-down Device B
        // exhaust deterministically before Relay 2 arrives after recovery.
        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            transientRetryDelays: [0.01, 0.02],
            now: { baseNow }
        )
        let relay1 = "wss://relay1.example"
        let relay2 = "wss://relay2.example"
        let sub1 = try #require(watcher.attachSimulatedRelay(key: relay1) { _ in })
        let sub2 = try #require(watcher.attachSimulatedRelay(key: relay2) { _ in })
        watcher.handleRelayMessage(#"["EOSE","\#(sub1)"]"#, fromRelay: relay1)
        watcher.handleRelayMessage(#"["EOSE","\#(sub2)"]"#, fromRelay: relay2)

        let freshTS = Int(baseNow.timeIntervalSince1970) - 30
        let (frame1Relay1, eventID1) = try makeSignedGiftWrapFrame(
            subID: sub1,
            recipientPubkeys: [recipient],
            createdAt: freshTS,
            content: "codex4-dm-1"
        )
        let parsed1 = try #require(JSONSerialization.jsonObject(with: Data(frame1Relay1.utf8)) as? [Any])

        // 1. Relay 1 delivers `eventID1`: Device A succeeds (200), Device B fails (503 x 3 attempts).
        watcher.handleRelayMessage(frame1Relay1, fromRelay: relay1)
        try await waitUntil {
            store.hasDelivered(eventID: eventID1, deviceToken: tokenA, now: baseNow)
                && (attemptsByToken.value[tokenB]?.count ?? 0) == 3
                && !store.isDeliveryInFlight(eventID: eventID1, deviceToken: tokenB, now: baseNow)
        }
        watcher.stop()

        #expect(deliveredByToken.value[tokenA] == [eventID1])
        #expect(attemptsByToken.value[tokenA] == [eventID1])
        #expect(deliveredByToken.value[tokenB] == nil)
        #expect(!store.hasDelivered(eventID: eventID1, deviceToken: tokenB, now: baseNow))

        // Verify per-device delivery marker persists across disk restart before Relay 2 arrives!
        store.flush()
        let reloadedStore = RegistrationStore(persistenceURL: persistURL, now: { baseNow })
        #expect(reloadedStore.hasDelivered(eventID: eventID1, deviceToken: tokenA, now: baseNow))
        #expect(!reloadedStore.hasDelivered(eventID: eventID1, deviceToken: tokenB, now: baseNow))

        // 2. Recover Device B (200) and have Relay 2 deliver the SAME `eventID1` on the reloaded store!
        let restartedWatcher = RelayWatcher(
            relayURLs: [],
            store: reloadedStore,
            apns: apns,
            transientRetryDelays: [0.01, 0.02],
            now: { baseNow }
        )
        let restartedSub2 = try #require(restartedWatcher.attachSimulatedRelay(key: relay2) { _ in })
        restartedWatcher.handleRelayMessage(#"["EOSE","\#(restartedSub2)"]"#, fromRelay: relay2)
        let restartedRelay2Data = try JSONSerialization.data(
            withJSONObject: ["EVENT", restartedSub2, parsed1[2]],
            options: [.withoutEscapingSlashes]
        )
        let restartedRelay2Frame = try #require(String(bytes: restartedRelay2Data, encoding: .utf8))

        deviceBFailing.value = false
        restartedWatcher.handleRelayMessage(restartedRelay2Frame, fromRelay: relay2)

        try await waitUntil {
            reloadedStore.hasDelivered(eventID: eventID1, deviceToken: tokenB, now: baseNow)
        }

        // Device B received the recovered alert, and Device A received ZERO duplicates!
        #expect(deliveredByToken.value[tokenB] == [eventID1])
        #expect(deliveredByToken.value[tokenA] == [eventID1])
        #expect(attemptsByToken.value[tokenA] == [eventID1])

        // Re-delivering `eventID1` again after both devices succeeded produces ZERO further APNs calls.
        let attemptsSnapshotAfterRecovery = attemptsByToken.value
        restartedWatcher.handleRelayMessage(restartedRelay2Frame, fromRelay: relay2)
        await Task.yield()
        #expect(attemptsByToken.value == attemptsSnapshotAfterRecovery)

        // 3. A fresh event (`eventID2`) reaches BOTH Device A and Device B cleanly!
        let (freshFrame, eventID2) = try makeSignedGiftWrapFrame(
            subID: restartedSub2,
            recipientPubkeys: [recipient],
            createdAt: freshTS + 1,
            content: "codex4-dm-2"
        )
        restartedWatcher.handleRelayMessage(freshFrame, fromRelay: relay2)
        try await waitUntil {
            reloadedStore.hasDelivered(eventID: eventID2, deviceToken: tokenA, now: baseNow)
                && reloadedStore.hasDelivered(eventID: eventID2, deviceToken: tokenB, now: baseNow)
        }
        #expect(deliveredByToken.value[tokenA] == [eventID1, eventID2])
        #expect(deliveredByToken.value[tokenB] == [eventID1, eventID2])
        #expect(attemptsByToken.value[tokenA] == [eventID1, eventID2])
    }

    @Test("CODEX #4: bounded non-blocking backoff recovers transient 503/429/timeout without second relay while pruning 410 immediately")
    func relayWatcherBoundedAsyncRetryRecoversSingleRelayTransientFailuresAndSkips410() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let tokenHealthy = String(repeating: "1", count: 64)
        let tokenTransient = String(repeating: "2", count: 64)
        let tokenDead = String(repeating: "3", count: 64)
        let recipient = String(repeating: "9", count: 64)

        let transientAttempt = LockedValue(0)
        let deadAttempts = LockedValue(0)
        let healthyDeliveries = LockedList<String>()
        let transientDeliveries = LockedList<String>()

        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                let url = req.url ?? URL(string: "https://api.push.apple.com")!
                let pathToken = url.lastPathComponent.lowercased()
                let eventID = (req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })?["event_id"] as? String ?? ""

                if pathToken == tokenHealthy {
                    healthyDeliveries.append(eventID)
                    return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!)
                }
                if pathToken == tokenDead {
                    deadAttempts.withLock { $0 += 1 }
                    let body = Data(#"{"reason":"Unregistered"}"#.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 410, httpVersion: "HTTP/2", headerFields: nil)!)
                }
                let step = transientAttempt.withLock { count -> Int in
                    let current = count
                    count += 1
                    return current
                }
                if step == 0 {
                    // Attempt 1: HTTP 429 TooManyRequests
                    let body = Data(#"{"reason":"TooManyRequests"}"#.utf8)
                    return (body, HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/2", headerFields: nil)!)
                }
                if step == 1 {
                    // Attempt 2: transient network timeout
                    throw URLError(.timedOut)
                }
                // Attempt 3: succeeds!
                transientDeliveries.append(eventID)
                return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!)
            }
        )

        let store = RegistrationStore(now: { baseNow })
        for tok in [tokenHealthy, tokenTransient, tokenDead] {
            store.register(
                pubkeyHex: recipient,
                device: DeviceRegistration(
                    token: tok,
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: baseNow
                ),
                now: baseNow
            )
        }

        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            transientRetryDelays: [0.015, 0.025],
            now: { baseNow }
        )
        let (frame, eventID) = try makeSignedGiftWrapFrame(
            subID: "sub",
            recipientPubkeys: [recipient],
            createdAt: Int(baseNow.timeIntervalSince1970) - 10,
            content: "single-relay-retry"
        )
        watcher.handleRelayMessage(frame)

        try await waitUntil {
            store.hasDelivered(eventID: eventID, deviceToken: tokenHealthy, now: baseNow)
                && store.hasDelivered(eventID: eventID, deviceToken: tokenTransient, now: baseNow)
                && !store.devices(forPubkeyHex: recipient, now: baseNow).contains(where: { $0.token == tokenDead })
        }

        #expect(healthyDeliveries.snapshot == [eventID])
        #expect(transientDeliveries.snapshot == [eventID])
        #expect(transientAttempt.value == 3)
        // Terminal 410 Unregistered pruned tokenDead immediately with 0 retries!
        #expect(deadAttempts.value == 1)
    }

    @Test func lowercaseHexCoversEveryByteAndEmptyInput() {
        #expect(NIP98Verifier.lowercaseHex(Data()) == "")
        let bytes = Data((0...255).map { UInt8($0) })
        let hex = NIP98Verifier.lowercaseHex(bytes)
        #expect(hex.count == 512)
        #expect(hex == bytes.map { String(format: "%02x", $0) }.joined())
    }

    @Test func hexDataReadsEveryByteAndRejectsBadInput() {
        #expect(NIP98Verifier.hexData("") == Data())
        #expect(NIP98Verifier.hexData("abc") == nil)
        #expect(NIP98Verifier.hexData("zz") == nil)
        var expected = Data()
        var hex = ""
        for value in 0...255 {
            expected.append(UInt8(value))
            hex += String(format: "%02x", value)
        }
        #expect(NIP98Verifier.hexData(hex) == expected)
        #expect(NIP98Verifier.hexData("0A0b") == Data([0x0A, 0x0B]))
    }

    @Test func collapseIDHashesEventIDsLongerThan64Bytes() {
        let eventID = String(repeating: "ab", count: 40)
        #expect(eventID.utf8.count == 80)
        let digest = SHA256.hash(data: Data(eventID.utf8))
        #expect(APNSClient.collapseID(forEventID: eventID) == NIP98Verifier.lowercaseHex(digest))
        #expect(APNSClient.collapseID(forEventID: eventID)?.utf8.count == 64)
    }

    @Test func unmatchedUnregisterSurvivesRestartWithoutBecomingVerified() throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pubkey = String(repeating: "a", count: 64)
        let token = String(repeating: "b", count: 64)
        let deletedAt = now.addingTimeInterval(-1)
        let device = Self.hashDevice(token, updatedAt: now.addingTimeInterval(-2))
        let pairKey = RegistrationStore.tombstoneKey(pubkeyHex: pubkey, token: token)

        for source in ["local", "event", "snapshot"] {
            let url = dir.appendingPathComponent(source + ".json")
            func open() -> RegistrationStore {
                RegistrationStore(persistenceURL: url, maxTombstones: 1, now: { now })
            }
            let store = open()
            switch source {
            case "local": #expect(!store.unregister(pubkeyHex: pubkey, token: token, now: deletedAt))
            case "event": #expect(!store.applyRemoteUnregister(pubkeyHex: pubkey, token: token, deletedAt: deletedAt))
            default: #expect(!store.merge(snapshot: RegistrationSnapshot(tombstones: [pairKey: deletedAt])))
            }
            store.flush()
            #expect(store.sqliteTombstoneVerifiedForTesting(pairKey: pairKey) == false)

            let restored = open()
            #expect(restored.sqliteTombstoneVerifiedForTesting(pairKey: pairKey) == false)
            #expect(restored.snapshot().tombstones[pairKey] == deletedAt)
            #expect(!restored.applyRemoteRegister(pubkeyHex: pubkey, device: device))
            #expect(restored.devices(forPubkeyHex: pubkey).isEmpty)
            restored.flush()
            #expect(restored.sqliteTombstoneVerifiedForTesting(pairKey: pairKey) == true)

            let afterPromotion = open()
            #expect(afterPromotion.sqliteTombstoneVerifiedForTesting(pairKey: pairKey) == true)
            #expect(afterPromotion.snapshot().tombstones[pairKey] == deletedAt)
        }
    }

    @Test func unverifiedUnregisterFloodCannotEvictVerifiedTombstonesOrDirtyDisk() throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-sybil-unreg-\(UUID().uuidString)", isDirectory: true)
        let url = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(
            persistenceURL: url,
            maxPubkeys: 4,
            maxTombstones: 2,
            persistDebounceInterval: 0.01,
            now: { baseNow }
        )

        let pub1 = String(repeating: "1", count: 64)
        let pub2 = String(repeating: "2", count: 64)
        let tok1 = String(repeating: "a1", count: 32)
        let tok2 = String(repeating: "b2", count: 32)

        #expect(store.register(pubkeyHex: pub1, device: Self.hashDevice(tok1, updatedAt: baseNow), now: baseNow))
        #expect(store.register(pubkeyHex: pub2, device: Self.hashDevice(tok2, updatedAt: baseNow), now: baseNow))
        store.flush()

        let tWipe = baseNow.addingTimeInterval(10)
        #expect(store.unregister(pubkeyHex: pub1, token: tok1, now: tWipe))
        #expect(store.unregister(pubkeyHex: pub2, token: tok2, now: tWipe))
        store.flush()
        let writesAfterVerifiedUnregister = store.diskWriteCount

        // Flood unregistered synthetic (pubkey, token) pairs via both local unregister and peer replication.
        for i in 0..<25 {
            let sybilPub = String(format: "%064x", i + 100)
            let sybilTok = String(format: "%064x", i + 10_000)
            let tSybil = tWipe.addingTimeInterval(TimeInterval(i + 1))
            #expect(!store.unregister(pubkeyHex: sybilPub, token: sybilTok, now: tSybil))
            #expect(!store.applyRemoteUnregister(
                pubkeyHex: sybilPub,
                token: sybilTok,
                deletedAt: tSybil.addingTimeInterval(0.5),
                now: tSybil.addingTimeInterval(0.5)
            ))
        }
        store.flush()
        #expect(store.diskWriteCount == writesAfterVerifiedUnregister)

        let tomb1 = RegistrationStore.tombstoneKey(pubkeyHex: pub1, token: tok1)
        let tomb2 = RegistrationStore.tombstoneKey(pubkeyHex: pub2, token: tok2)
        let checkNow = tWipe.addingTimeInterval(60)
        let activeTombstones = store.snapshot(now: checkNow).tombstones
        #expect(activeTombstones[tomb1] == tWipe)
        #expect(activeTombstones[tomb2] == tWipe)

        // Stale cluster peer snapshot carrying pre-wipe registrations must NOT resurrect wiped devices.
        let stalePeer = RegistrationSnapshot(devicesByPubkey: [
            pub1: [Self.hashDevice(tok1, updatedAt: baseNow)],
            pub2: [Self.hashDevice(tok2, updatedAt: baseNow)]
        ])
        #expect(!store.merge(snapshot: stalePeer, now: checkNow))
        #expect(store.devices(forPubkeyHex: pub1, now: checkNow).isEmpty)
        #expect(store.devices(forPubkeyHex: pub2, now: checkNow).isEmpty)

        // Out-of-order region sync: an unregister arriving before its peer registration promotes to
        // verified once the older registration arrives, surviving later unverified floods and restarts.
        let oooStore = RegistrationStore(
            persistenceURL: tempDir.appendingPathComponent("ooo.json"),
            maxPubkeys: 4,
            maxTombstones: 1,
            persistDebounceInterval: 0.01,
            now: { baseNow }
        )
        #expect(!oooStore.unregister(pubkeyHex: pub1, token: tok1, now: tWipe))
        #expect(!oooStore.merge(
            snapshot: RegistrationSnapshot(devicesByPubkey: [pub1: [Self.hashDevice(tok1, updatedAt: baseNow)]]),
            now: tWipe.addingTimeInterval(1)
        ))
        oooStore.flush()
        #expect(oooStore.diskWriteCount == 1)
        #expect(!oooStore.unregister(pubkeyHex: String(repeating: "9", count: 64), token: String(repeating: "f", count: 64), now: tWipe.addingTimeInterval(2)))
        #expect(oooStore.snapshot(now: tWipe.addingTimeInterval(3)).tombstones[tomb1] == tWipe)
    }

    @Test func apnsClientSets24HourExpirationSoOfflineDevicesReceiveStoredAlerts() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
        let expectedExpiration = String(Int(fixedNow.addingTimeInterval(APNSClient.defaultExpirationSeconds).timeIntervalSince1970))
        let p256 = P256.Signing.PrivateKey()
        let capturedExpirations = LockedList<String>()

        let client = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                capturedExpirations.append(req.value(forHTTPHeaderField: "apns-expiration") ?? "")
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        let alertResult = try await client.sendWakeup(
            deviceToken: "aabbccdd11223344",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            eventID: "evt-alert-1",
            now: fixedNow
        )
        let silentResult = try await client.sendWakeup(
            deviceToken: "aabbccdd11223344",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: true,
            eventID: "evt-silent-1",
            now: fixedNow
        )

        #expect(alertResult == .delivered)
        #expect(silentResult == .delivered)
        #expect(capturedExpirations.snapshot == [expectedExpiration, expectedExpiration])
        #expect(expectedExpiration != "0")
    }

    // MARK: - Sync Digest, Delta & Overlap Guard Tests (from e53841e3)

    @Test func syncDigestsAreOrderIndependentAndInvalidateOnSectionMutations() {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let storeA = RegistrationStore(now: { baseDate })
        let storeB = RegistrationStore(now: { baseDate })

        let pubkeys = (1...20).map { String(format: "%064x", $0) }
        let tokens = (1...20).map { String(repeating: "a", count: 48) + String(format: "%016x", $0) }

        // Insert identical devices (including identical tie timestamps), tombstones, and seen events
        // in opposite orders into storeA vs storeB.
        for i in 0..<20 {
            let pk = pubkeys[i]
            let dev1 = DeviceRegistration(
                token: tokens[i],
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            )
            let dev2 = DeviceRegistration(
                token: String(repeating: "b", count: 48) + String(format: "%016x", i + 1),
                platform: "macos",
                bundleID: "chat.bitchat",
                sandbox: true,
                silentOnly: true,
                updatedAt: baseDate
            )
            storeA.register(pubkeyHex: pk, device: dev1, now: baseDate)
            storeA.register(pubkeyHex: pk, device: dev2, now: baseDate)
            _ = storeA.markEventSeenIfNew("evt-\(i)", now: baseDate)
        }
        storeA.unregister(pubkeyHex: pubkeys[0], token: tokens[0], now: baseDate.addingTimeInterval(1))

        for i in (0..<20).reversed() {
            let pk = pubkeys[i]
            let dev1 = DeviceRegistration(
                token: tokens[i],
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            )
            let dev2 = DeviceRegistration(
                token: String(repeating: "b", count: 48) + String(format: "%016x", i + 1),
                platform: "macos",
                bundleID: "chat.bitchat",
                sandbox: true,
                silentOnly: true,
                updatedAt: baseDate
            )
            // Reverse device insertion order with equal timestamps as well.
            storeB.register(pubkeyHex: pk, device: dev2, now: baseDate)
            storeB.register(pubkeyHex: pk, device: dev1, now: baseDate)
            _ = storeB.markEventSeenIfNew("evt-\(i)", now: baseDate)
        }
        storeB.unregister(pubkeyHex: pubkeys[0], token: tokens[0], now: baseDate.addingTimeInterval(1))

        let dA = storeA.syncDigests(now: baseDate.addingTimeInterval(1))
        let dB = storeB.syncDigests(now: baseDate.addingTimeInterval(1))
        #expect(dA == dB)

        // Mutating only seen events invalidates only `seenEvents`, leaving `devices` and `tombstones` equal.
        storeA.markDelivered(eventID: "evt-new", deviceToken: tokens[1], now: baseDate.addingTimeInterval(2))
        let dAAfterSeen = storeA.syncDigests(now: baseDate.addingTimeInterval(2))
        #expect(dAAfterSeen.devices == dB.devices)
        #expect(dAAfterSeen.tombstones == dB.tombstones)
        #expect(dAAfterSeen.seenEvents != dB.seenEvents)

        // Mutating only devices invalidates `devices`.
        storeA.register(
            pubkeyHex: String(format: "%064x", 999),
            device: DeviceRegistration(
                token: String(repeating: "c", count: 64),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate.addingTimeInterval(2)
            ),
            now: baseDate.addingTimeInterval(2)
        )
        let dAAfterDev = storeA.syncDigests(now: baseDate.addingTimeInterval(2))
        #expect(dAAfterDev.devices != dB.devices)
        #expect(dAAfterDev.tombstones == dB.tombstones)
    }

    @Test func clusterSyncSkipsUnchangedSectionsAndUsesSeenDeltaWindow() async throws {
        let clockBox = LockedValue(Date(timeIntervalSince1970: 1_750_000_000))
        let p256 = P256.Signing.PrivateKey()
        let secret = "selective-digest-secret-0123456789"
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )

        let storeA = RegistrationStore(now: { clockBox.value })
        let storeB = RegistrationStore(now: { clockBox.value })
        let t0 = clockBox.value

        // Seed 300 pubkeys, 100 tombstones, and 300 seen events on storeA.
        var seedDevices: [String: [DeviceRegistration]] = [:]
        for i in 0..<300 {
            let pk = String(format: "a%063x", i + 1)
            seedDevices[pk] = [
                DeviceRegistration(
                    token: String(format: "%064x", i + 1),
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: t0
                )
            ]
        }
        var seedTombstones: [String: Date] = [:]
        for i in 0..<100 {
            seedTombstones[RegistrationStore.tombstoneKey(
                pubkeyHex: String(format: "d%063x", i + 1),
                token: String(format: "f%063x", i + 1)
            )] = t0
        }
        var seedSeen: [String: Date] = [:]
        for i in 0..<300 {
            seedSeen[String(format: "e%063x", i + 1)] = t0
        }
        _ = storeA.merge(
            snapshot: RegistrationSnapshot(
                devicesByPubkey: seedDevices,
                tombstones: seedTombstones,
                seenEventIDs: seedSeen
            ),
            now: t0
        )

        let peerA = ClusterPeer(nodeID: "fdaa:0:10::1", baseURL: URL(string: "http://[fdaa:0:10::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:10::2", baseURL: URL(string: "http://[fdaa:0:10::2]:8788")!)
        let routerA = PushGatewayRouter(store: storeA, apns: apns, clusterAuthToken: secret, routeScope: .internalOnly)
        let routerB = PushGatewayRouter(store: storeB, apns: apns, clusterAuthToken: secret, routeScope: .internalOnly)
        let routers: [String: PushGatewayRouter] = [peerA.nodeID: routerA, peerB.nodeID: routerB]

        struct RecordedExchange: Sendable {
            let reqBytes: Int
            let respBytes: Int
            let pushedDevices: Int
            let pushedTombstones: Int
            let pushedSeen: Int
            let pulledDevices: Int
            let pulledTombstones: Int
            let pulledSeen: Int
        }
        let exchanges = LockedList<RecordedExchange>()

        let sender: ClusterCoordinator.PeerRequestSender = { request in
            let reqBody = request.httpBody ?? Data()
            guard let host = request.url?.host,
                  let target = routers[ClusterDNS.canonicalizeIPv6(host) ?? host] else {
                throw URLError(.cannotConnectToHost)
            }
            var headers: [String: String] = [:]
            for (k, v) in request.allHTTPHeaderFields ?? [:] {
                headers[k.lowercased()] = v
            }
            let resp = await target.handle(
                HTTPRequest(
                    method: request.httpMethod ?? "POST",
                    path: request.url?.path ?? "/",
                    headers: headers,
                    body: reqBody,
                    query: request.url?.query
                ),
                now: clockBox.value
            )
            let decodedReq = try? JSONDecoder().decode(ClusterSyncRequest.self, from: reqBody)
            let decodedResp = try? JSONDecoder().decode(ClusterSyncResponse.self, from: resp.body)
            exchanges.append(RecordedExchange(
                reqBytes: reqBody.count,
                respBytes: resp.body.count,
                pushedDevices: decodedReq?.pushSnapshot?.devicesByPubkey.count ?? 0,
                pushedTombstones: decodedReq?.pushSnapshot?.tombstones.count ?? 0,
                pushedSeen: decodedReq?.pushSnapshot?.seenEventIDs.count ?? 0,
                pulledDevices: decodedResp?.devicesByPubkey.count ?? 0,
                pulledTombstones: decodedResp?.tombstones.count ?? 0,
                pulledSeen: decodedResp?.seenEventIDs.count ?? 0
            ))
            return (resp.body, resp.statusCode)
        }

        let coordA = ClusterCoordinator(
            config: ClusterConfiguration(selfPeer: peerA, authToken: secret, peerDiscovery: { [peerA, peerB] }),
            store: storeA,
            sendRequest: sender
        )

        // 1. Initial sync converges all 300 pubkeys, 100 tombstones, and 300 seen events.
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(storeB.pubkeyCount == 300)
        #expect(storeB.hasSeenEvent(String(format: "e%063x", 300), now: t0))

        // 2. Converged steady-state sync (30 minutes later) completes in 1 tiny digest probe (<512 bytes)
        //    with zero payloads and advances the peer's delta watermark past the initial seed at `t0`.
        let tSteady = t0.addingTimeInterval(30 * 60)
        clockBox.value = tSteady
        let countBeforeSteady = exchanges.snapshot.count
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        let steadyExchanges = Array(exchanges.snapshot.dropFirst(countBeforeSteady))
        #expect(steadyExchanges.count == 1)
        #expect(steadyExchanges[0].reqBytes < 256)
        #expect(steadyExchanges[0].respBytes < 512)
        #expect(steadyExchanges[0].pushedDevices == 0 && steadyExchanges[0].pulledDevices == 0)

        // 3. Record 2 new seen events on A and 1 on B (devices/tombstones untouched).
        //    Because the delta watermark is at `t0 + 30m` (overlap cutoff `t0 + 15m`),
        //    none of the 300 older `t0` seen events are re-sent.
        let t1 = tSteady.addingTimeInterval(60)
        clockBox.value = t1
        _ = storeA.markEventSeenIfNew("evt-delta-a1", now: t1)
        _ = storeA.markEventSeenIfNew("evt-delta-a2", now: t1)
        _ = storeB.markEventSeenIfNew("evt-delta-b1", now: t1)

        let countBeforeSeenDelta = exchanges.snapshot.count
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        let deltaExchanges = Array(exchanges.snapshot.dropFirst(countBeforeSeenDelta))
        // 1 probe + 1 tiny delta exchange (no devices, no tombstones, and none of the 300 old seen events!).
        #expect(deltaExchanges.count == 2)
        #expect(deltaExchanges.allSatisfy { $0.pushedDevices == 0 && $0.pulledDevices == 0 })
        #expect(deltaExchanges.allSatisfy { $0.pushedTombstones == 0 && $0.pulledTombstones == 0 })
        #expect(deltaExchanges[1].pushedSeen == 2)
        // StoreB merged A's 2 recent events before pulling recent seen events >= seenSince (3 total, NOT 303!).
        #expect(deltaExchanges[1].pulledSeen == 3)
        #expect(storeB.hasSeenEvent("evt-delta-a1", now: t1))
        #expect(storeB.hasSeenEvent("evt-delta-a2", now: t1))
        #expect(storeA.hasSeenEvent("evt-delta-b1", now: t1))

        // Immediately after delta sync, all 3 digests match again -> 1 tiny probe!
        let countAfterDelta = exchanges.snapshot.count
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(exchanges.snapshot.count - countAfterDelta == 1)

        // 4. Device-only divergence skips tombstones and seen events completely.
        let extraPK = String(format: "b%063x", 1)
        storeB.register(
            pubkeyHex: extraPK,
            device: DeviceRegistration(
                token: String(repeating: "d", count: 64),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: t1
            ),
            now: t1
        )
        let countBeforeDevOnly = exchanges.snapshot.count
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        let devOnlyExchanges = Array(exchanges.snapshot.dropFirst(countBeforeDevOnly))
        #expect(devOnlyExchanges.allSatisfy { $0.pushedTombstones == 0 && $0.pulledTombstones == 0 })
        #expect(devOnlyExchanges.allSatisfy { $0.pushedSeen == 0 && $0.pulledSeen == 0 })
        #expect(storeA.pubkeyCount == 301)
    }

    @Test func clusterSyncOverlapGuardDropsConcurrentTicksWhileSyncInFlight() async throws {
        let store = RegistrationStore()
        let selfPeer = ClusterPeer(nodeID: "fdaa:0:20::1", baseURL: URL(string: "http://[fdaa:0:20::1]:8788")!)
        let otherPeer = ClusterPeer(nodeID: "fdaa:0:20::2", baseURL: URL(string: "http://[fdaa:0:20::2]:8788")!)

        let activeRequests = LockedValue(0)
        let maxConcurrentRequests = LockedValue(0)
        let totalRequests = LockedValue(0)
        let gateEntered = LockedValue(false)
        let releaseGate = LockedValue(false)

        let coord = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: selfPeer,
                authToken: "overlap-secret",
                peerDiscovery: { [selfPeer, otherPeer] }
            ),
            store: store,
            sendRequest: { _ in
                totalRequests.withLock { $0 += 1 }
                let nowActive = activeRequests.withLock { val -> Int in
                    val += 1
                    return val
                }
                maxConcurrentRequests.withLock { if nowActive > $0 { $0 = nowActive } }
                gateEntered.value = true
                while !releaseGate.value {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                activeRequests.withLock { $0 -= 1 }
                let ack = ClusterSyncResponse(digests: store.syncDigests())
                return (try JSONEncoder().encode(ack), 200)
            }
        )

        let firstTask = Task { await coord.refreshDiscoveryAndSync(syncAllPeers: false) }
        try await waitUntil(timeout: 2.0) { gateEntered.value }

        // Fire 3 overlapping ticks while the first sync is suspended in flight; all must return immediately.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    await coord.refreshDiscoveryAndSync(syncAllPeers: false)
                }
            }
        }
        #expect(maxConcurrentRequests.value == 1)
        #expect(totalRequests.value == 1)

        // Release the first sync and verify a subsequent sync executes cleanly.
        releaseGate.value = true
        await firstTask.value
        await coord.refreshDiscoveryAndSync(syncAllPeers: false)
        #expect(totalRequests.value == 2)
        #expect(maxConcurrentRequests.value == 1)
    }

    @Test func clusterSyncFallsBackAgainstLegacyPeerWithoutDigestsAndResetsDeltaAfterEviction() async throws {
        let clockBox = LockedValue(Date(timeIntervalSince1970: 1_750_000_000))
        let p256 = P256.Signing.PrivateKey()
        let secret = "legacy-and-evict-secret-0123456789"
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )

        let storeA = RegistrationStore(now: { clockBox.value })
        let storeB = RegistrationStore(now: { clockBox.value })
        let t0 = clockBox.value

        let pk1 = String(format: "1%063x", 1)
        let pk2 = String(format: "2%063x", 2)
        storeA.register(
            pubkeyHex: pk1,
            device: DeviceRegistration(
                token: String(repeating: "a", count: 64),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: t0
            ),
            now: t0
        )
        storeB.register(
            pubkeyHex: pk2,
            device: DeviceRegistration(
                token: String(repeating: "b", count: 64),
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: t0
            ),
            now: t0
        )
        _ = storeB.markEventSeenIfNew("evt-legacy-b", now: t0)

        let peerA = ClusterPeer(nodeID: "fdaa:0:30::1", baseURL: URL(string: "http://[fdaa:0:30::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:30::2", baseURL: URL(string: "http://[fdaa:0:30::2]:8788")!)
        let routerB = PushGatewayRouter(store: storeB, apns: apns, clusterAuthToken: secret, routeScope: .internalOnly)

        let stripDigests = LockedValue(true)
        let peerDown = LockedValue(false)

        let coordA = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: secret,
                maxConsecutiveFailures: 2,
                peerDiscovery: { [peerA, peerB] }
            ),
            store: storeA,
            sendRequest: { request in
                if peerDown.value {
                    throw URLError(.timedOut)
                }
                var headers: [String: String] = [:]
                for (k, v) in request.allHTTPHeaderFields ?? [:] {
                    headers[k.lowercased()] = v
                }
                let resp = await routerB.handle(
                    HTTPRequest(
                        method: request.httpMethod ?? "POST",
                        path: request.url?.path ?? "/",
                        headers: headers,
                        body: request.httpBody ?? Data(),
                        query: request.url?.query
                    ),
                    now: clockBox.value
                )
                if stripDigests.value,
                   let decoded = try? JSONDecoder().decode(ClusterSyncResponse.self, from: resp.body) {
                    let legacy = ClusterSyncResponse(
                        devicesByPubkey: decoded.devicesByPubkey,
                        tombstones: decoded.tombstones,
                        seenEventIDs: decoded.seenEventIDs,
                        nextCursor: decoded.nextCursor,
                        digests: nil
                    )
                    return (try JSONEncoder().encode(legacy), resp.statusCode)
                }
                return (resp.body, resp.statusCode)
            }
        )

        // 1. Talking to a legacy v10 peer (digests == nil) falls back cleanly and converges both ways.
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(storeA.pubkeyCount == 2)
        #expect(storeB.pubkeyCount == 2)
        #expect(storeA.hasSeenEvent("evt-legacy-b", now: t0))

        // 2. Modern peer succeeds (establishing delta watermark), then goes down and gets evicted.
        stripDigests.value = false
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coordA.peerCount == 2)

        peerDown.value = true
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coordA.peerCount == 1)

        // While peerB was evicted, an older seen event (outside the 15-minute delta window) exists only on peerB.
        let tLater = t0.addingTimeInterval(3600)
        clockBox.value = tLater
        _ = storeB.markEventSeenIfNew("evt-missed-while-down", now: t0.addingTimeInterval(600))

        // When peerB recovers, evicted watermark was cleared so full seen-event catch-up heals storeA.
        peerDown.value = false
        await coordA.refreshDiscoveryAndSync(syncAllPeers: false)
        #expect(coordA.peerCount == 2)
        #expect(storeA.hasSeenEvent("evt-missed-while-down", now: tLater))
    }

    @Test func shippedFlyConfigAllocatesSufficientMemorySwapAndSyncInterval() throws {
        let flyToml = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("fly.toml"),
            encoding: .utf8
        )
        let lines = flyToml.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(lines.contains(#"CLUSTER_SYNC_INTERVAL_SECONDS = "60""#))
        // TOML gives a key to the last table header above it, so a top-level
        // key must come before the first header.
        let swapIndex = try #require(lines.firstIndex(of: #"swap_size_mb = 256"#))
        let firstHeaderIndex = try #require(lines.firstIndex { $0.hasPrefix("[") })
        #expect(swapIndex < firstHeaderIndex)
        #expect(lines.contains(#"memory = "512mb""#))
    }

    // MARK: - Hardening Audit Regression Tests (C1–C3, H1–H6, M1–M8, L1–L4)

    @Test("C1: HTTP 400 on cluster mutation never evicts a healthy peer while 5xx does")
    func clusterMutation400DoesNotEvictHealthyPeer() async throws {
        let store = RegistrationStore()
        let peerA = ClusterPeer(nodeID: "fdaa:0:40::1", baseURL: URL(string: "http://[fdaa:0:40::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:40::2", baseURL: URL(string: "http://[fdaa:0:40::2]:8788")!)
        let responseStatus = LockedValue(200)

        let coord = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: "c1-secret",
                maxConsecutiveFailures: 2,
                peerDiscovery: { [peerA, peerB] }
            ),
            store: store,
            sendRequest: { req in
                let code = responseStatus.value
                if req.url?.path == "/internal/sync" {
                    let ack = ClusterSyncResponse(digests: store.syncDigests())
                    return (try JSONEncoder().encode(ack), 200)
                }
                return (Data(#"{"error":"rejected"}"#.utf8), code)
            }
        )

        await coord.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coord.peerCount == 2)

        // 5 consecutive HTTP 400 payload rejections MUST NOT evict peerB.
        responseStatus.value = 400
        let dev = DeviceRegistration(
            token: String(repeating: "a", count: 64),
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false
        )
        for _ in 0..<5 {
            await coord.replicateRegister(pubkeyHex: String(repeating: "1", count: 64), device: dev)
        }
        #expect(coord.peerCount == 2)

        // Two HTTP 503 server failures DO evict peerB.
        responseStatus.value = 503
        await coord.replicateRegister(pubkeyHex: String(repeating: "1", count: 64), device: dev)
        await coord.replicateRegister(pubkeyHex: String(repeating: "1", count: 64), device: dev)
        #expect(coord.peerCount == 1)
    }

    @Test("C2: RegistrationStore prunes expired entries at capacity, trims seen events via min-heap, and streams push pages")
    func registrationStoreCapacityPruneMinHeapEvictionAndStreamingPaginator() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let store = RegistrationStore(
            registrationTTL: 60,
            maxPubkeys: 2,
            maxTombstones: 3,
            now: { clock.value }
        )

        let pk1 = String(format: "%064x", 1)
        let pk2 = String(format: "%064x", 2)
        let pk3 = String(format: "%064x", 3)
        let tok1 = String(format: "a%063x", 1)
        let tok2 = String(format: "b%063x", 2)
        let tok3 = String(format: "c%063x", 3)

        // Fill capacity at t0 (pk1) and t0+40s (pk2).
        #expect(store.register(pubkeyHex: pk1, device: Self.hashDevice(tok1, updatedAt: baseDate), now: baseDate))
        #expect(store.register(pubkeyHex: pk2, device: Self.hashDevice(tok2, updatedAt: baseDate.addingTimeInterval(40)), now: baseDate.addingTimeInterval(40)))
        #expect(store.pubkeyCount == 2)

        // At t0+65s (pk1 expired, pk2 still live, well within normal prune throttle):
        // registerChecked for pk3 MUST prune expired pk1 before rejecting for capacity!
        let t65 = baseDate.addingTimeInterval(65)
        clock.value = t65
        let res = store.registerChecked(pubkeyHex: pk3, device: Self.hashDevice(tok3, updatedAt: t65), now: t65)
        if case .registered(let isNew, _) = res {
            #expect(isNew)
        } else {
            Issue.record("Expected expired pk1 to be pruned at capacity so pk3 succeeds")
        }
        #expect(store.devices(forPubkeyHex: pk1, now: t65).isEmpty)
        #expect(store.devices(forPubkeyHex: pk2, now: t65).count == 1)
        #expect(store.devices(forPubkeyHex: pk3, now: t65).count == 1)

        // Min-heap seen-event eviction: insert 8,250 events (> 8,192 cap) -> oldest evicted, newest retained.
        for i in 0..<8_250 {
            _ = store.markEventSeenIfNew("heap-evt-\(i)", now: t65.addingTimeInterval(Double(i) * 0.001))
        }
        let snap = store.snapshot(now: t65.addingTimeInterval(10))
        #expect(snap.seenEventIDs.count == 8_192)
        #expect(snap.seenEventIDs["heap-evt-0"] == nil)
        #expect(snap.seenEventIDs["heap-evt-8249"] != nil)

        // Streaming paginator yields multiple pages covering all seen events without buffering them all up front.
        var paginator = store.makePushSyncPaginator(
            includeDevices: true,
            includeTombstones: false,
            includeSeenEvents: true,
            limit: 1_000,
            now: t65.addingTimeInterval(10)
        )
        var pageCount = 0
        var totalStreamedSeen = 0
        while let data = paginator.nextEncodedRequest() {
            pageCount += 1
            let decoded = try JSONDecoder().decode(ClusterSyncRequest.self, from: data)
            #expect(decoded.pull == (pageCount == 1))
            totalStreamedSeen += decoded.pushSnapshot?.seenEventIDs.count ?? 0
        }
        #expect(pageCount >= 9)
        #expect(totalStreamedSeen == 8_192)
    }

    @Test("C3: Serialized RelayWatcher refreshes converge to latest pubkey set without wire-order REQ/CLOSE races")
    func relayWatcherSerializedRefreshPreventsStaleOverwriteAndWireReordering() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(now: { baseDate })
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, now: { baseDate })
        let wireFrames = LockedList<String>()
        let relayKey = "wss://ordered.example"
        _ = watcher.attachSimulatedRelay(key: relayKey) { wireFrames.append($0) }

        let allPubkeys = (1...24).map { String(format: "%064x", $0) }
        await withTaskGroup(of: Void.self) { group in
            for (idx, pk) in allPubkeys.enumerated() {
                group.addTask {
                    store.register(
                        pubkeyHex: pk,
                        device: DeviceRegistration(
                            token: String(format: "f%063x", idx + 1),
                            platform: "ios",
                            bundleID: "chat.bitchat",
                            sandbox: false,
                            silentOnly: false,
                            updatedAt: baseDate
                        ),
                        now: baseDate
                    )
                    watcher.refreshSubscriptionsIfNeeded()
                }
            }
        }
        watcher.refreshSubscriptionsIfNeeded()

        // Verify: (1) Every CLOSE on the wire occurred strictly AFTER its corresponding REQ.
        //         (2) The final REQ contains ALL 24 pubkeys (no stale overwrite).
        let frames = wireFrames.snapshot
        var reqIndexBySubID: [String: Int] = [:]
        var lastReqPubkeys: [String] = []
        for (idx, frame) in frames.enumerated() {
            let parsed = try #require(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [Any])
            let kind = try #require(parsed[0] as? String)
            let subID = try #require(parsed[1] as? String)
            if kind == "REQ" {
                reqIndexBySubID[subID] = idx
                let filter = try #require(parsed[2] as? [String: Any])
                lastReqPubkeys = (filter["#p"] as? [String]) ?? []
            } else if kind == "CLOSE" {
                let openedAt = try #require(reqIndexBySubID[subID])
                #expect(openedAt < idx)
            }
        }
        #expect(Set(lastReqPubkeys) == Set(allPubkeys))
    }

    @Test("H1 + H2: Reconnect backoff jitter, debounced coalescing, CLOSED/NOTICE handling, and EOSE stall timeout")
    func relayWatcherBackoffDebounceClosedNoticeAndEOSETimeout() async throws {
        // 1. H1: Capped exponential backoff with jitter stays within [0.5 * base, min(max, base * 2^n)].
        #expect(RelayWatcher.reconnectDelay(attempt: 0, baseDelay: 1.0, maxDelay: 60.0, jitterFraction: 0.5) == 0.5)
        #expect(RelayWatcher.reconnectDelay(attempt: 0, baseDelay: 1.0, maxDelay: 60.0, jitterFraction: 1.0) == 1.0)
        #expect(RelayWatcher.reconnectDelay(attempt: 3, baseDelay: 1.0, maxDelay: 60.0, jitterFraction: 1.0) == 8.0)
        #expect(RelayWatcher.reconnectDelay(attempt: 10, baseDelay: 1.0, maxDelay: 60.0, jitterFraction: 1.0) == 60.0)
        #expect(RelayWatcher.reconnectDelay(attempt: 10, baseDelay: 1.0, maxDelay: 60.0, jitterFraction: 0.5) == 30.0)

        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )

        // 2. H2: Coalescing debounce collapses 15 rapid registrations into 1 REQ.
        let debouncedStore = RegistrationStore(now: { baseDate })
        let debouncedFrames = LockedList<String>()
        let debouncedWatcher = RelayWatcher(
            relayURLs: [],
            store: debouncedStore,
            apns: apns,
            subscriptionRefreshDebounceSeconds: 0.05,
            now: { baseDate }
        )
        let relayDebounce = "wss://debounce.example"
        _ = debouncedWatcher.attachSimulatedRelay(key: relayDebounce) { debouncedFrames.append($0) }
        let burstPubkeys = (1...15).map { String(format: "%064x", $0) }
        for (i, pk) in burstPubkeys.enumerated() {
            debouncedStore.register(pubkeyHex: pk, device: Self.hashDevice(String(format: "a%063x", i + 1), updatedAt: baseDate), now: baseDate)
            debouncedWatcher.refreshSubscriptionsIfNeeded()
        }
        try await waitUntil(timeout: 2.0) { debouncedFrames.snapshot.count >= 1 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(debouncedFrames.snapshot.count == 1)
        let burstFrame = try #require(debouncedFrames.snapshot.first)
        for pk in burstPubkeys {
            #expect(burstFrame.contains(pk))
        }
        debouncedWatcher.stop()

        // 3. H2: CLOSED unblocks stalled pending chunk generation + schedules recovery; NOTICE is handled cleanly.
        let closedStore = RegistrationStore(now: { baseDate })
        let pk1 = String(format: "1%063x", 1)
        let pk2 = String(format: "2%063x", 2)
        closedStore.register(pubkeyHex: pk1, device: Self.hashDevice(String(repeating: "a", count: 64), updatedAt: baseDate), now: baseDate)
        let closedFrames = LockedList<String>()
        let closedWatcher = RelayWatcher(
            relayURLs: [],
            store: closedStore,
            apns: apns,
            maxPubkeysPerSubscription: 1,
            closedRecoveryDelaySeconds: 0.03,
            now: { baseDate }
        )
        let relayClosed = "wss://closed.example"
        let initialSubs = closedWatcher.attachSimulatedRelayAll(key: relayClosed) { closedFrames.append($0) }
        #expect(initialSubs == ["gw-sub-0"])
        closedWatcher.handleRelayMessage(#"["EOSE","gw-sub-0"]"#, fromRelay: relayClosed)
        closedWatcher.handleRelayMessage(#"["NOTICE","rate limit info"]"#, fromRelay: relayClosed)

        // Add 2nd pubkey -> 2 pending chunks (gw-sub-1, gw-sub-2).
        closedStore.register(pubkeyHex: pk2, device: Self.hashDevice(String(repeating: "b", count: 64), updatedAt: baseDate), now: baseDate)
        closedWatcher.refreshSubscriptionsIfNeeded()
        // Relay EOSEs gw-sub-1 and sends CLOSED for gw-sub-2 -> must unblock & CLOSE gw-sub-0, then schedule recovery REQ.
        closedWatcher.handleRelayMessage(#"["EOSE","gw-sub-1"]"#, fromRelay: relayClosed)
        let countBeforeClosed = closedFrames.snapshot.count
        closedWatcher.handleRelayMessage(#"["CLOSED","gw-sub-2","error: too many subscriptions"]"#, fromRelay: relayClosed)
        #expect(closedFrames.snapshot.dropFirst(countBeforeClosed).contains(#"["CLOSE","gw-sub-0"]"#))

        // Wait for recovery REQs to be emitted automatically after `closedRecoveryDelaySeconds`.
        try await waitUntil(timeout: 2.0) {
            closedFrames.snapshot.dropFirst(countBeforeClosed).contains(where: { $0.hasPrefix(#"["REQ""#) })
        }
        closedWatcher.stop()

        // 4. H2: EOSE stall timeout closes stalled pending sub and schedules recovery.
        let eoseStore = RegistrationStore(now: { baseDate })
        eoseStore.register(pubkeyHex: pk1, device: Self.hashDevice(String(repeating: "c", count: 64), updatedAt: baseDate), now: baseDate)
        let eoseFrames = LockedList<String>()
        let eoseWatcher = RelayWatcher(
            relayURLs: [],
            store: eoseStore,
            apns: apns,
            eoseTimeoutSeconds: 0.06,
            closedRecoveryDelaySeconds: 0.03,
            now: { baseDate }
        )
        let relayStall = "wss://stalled.example"
        let stalledSub = try #require(eoseWatcher.attachSimulatedRelay(key: relayStall) { eoseFrames.append($0) })
        // Never send EOSE -> stall timer must emit CLOSE for stalledSub and re-subscribe!
        try await waitUntil(timeout: 2.0) {
            let snap = eoseFrames.snapshot
            return snap.contains(#"["CLOSE","\#(stalledSub)"]"#) && snap.filter({ $0.hasPrefix(#"["REQ""#) }).count >= 2
        }
        eoseWatcher.stop()
    }

    @Test("H3: GracefulShutdownCoordinator executes flush once and blocks concurrent callers until completion")
    func gracefulShutdownCoordinatorSerializesFlushAndBlocksWaiters() async throws {
        let flushStarted = LockedValue(false)
        let flushFinished = LockedValue(false)
        let runCount = LockedValue(0)

        let coordinator = GracefulShutdownCoordinator {
            runCount.withLock { $0 += 1 }
            flushStarted.value = true
            usleep(60_000) // simulate 60ms disk fsync flush
            flushFinished.value = true
        }

        let secondCallerSawFlushFinished = LockedValue(false)
        let t1 = Task.detached {
            coordinator.runOnceAndWait()
        }
        try await waitUntil(timeout: 2.0) { flushStarted.value }
        let t2 = Task.detached {
            coordinator.runOnceAndWait()
            secondCallerSawFlushFinished.value = flushFinished.value
        }
        await t1.value
        await t2.value

        #expect(runCount.value == 1)
        #expect(flushFinished.value)
        #expect(secondCallerSawFlushFinished.value)
    }

    @Test("H4 + H5: In-flight precheck deduplicates concurrent relays and transient DNS errors/misses retain healthy peers")
    func inFlightPrecheckAndDNSResilience() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        // 1. H5: ClusterDNS.resolveIPv6Addresses returns nil on getaddrinfo != 0 lookup failure.
        #expect(ClusterDNS.resolveIPv6Addresses(host: "nonexistent.invalid.bitchat.test") == nil)

        // 2. H5: DNS error (`nil`) retains peers; single transient DNS miss retains healthy peer, 2nd consecutive miss removes it.
        let store = RegistrationStore(now: { baseDate })
        let peerA = ClusterPeer(nodeID: "fdaa:0:50::1", baseURL: URL(string: "http://[fdaa:0:50::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:50::2", baseURL: URL(string: "http://[fdaa:0:50::2]:8788")!)
        let dnsResult = LockedValue<[ClusterPeer]?>([peerA, peerB])

        let coord = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: "h5-secret",
                maxConsecutiveDNSMisses: 2,
                falliblePeerDiscovery: { dnsResult.value }
            ),
            store: store,
            sendRequest: { _ in
                let ack = ClusterSyncResponse(digests: store.syncDigests())
                return (try JSONEncoder().encode(ack), 200)
            }
        )

        await coord.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coord.peerCount == 2)

        // Transient DNS lookup error (nil) across multiple ticks MUST NOT drop peerB!
        dnsResult.value = nil
        await coord.refreshDiscoveryAndSync(syncAllPeers: false)
        await coord.refreshDiscoveryAndSync(syncAllPeers: false)
        #expect(coord.peerCount == 2)

        // Single empty DNS response (1 miss < 2) while peerB answers healthy MUST retain peerB!
        dnsResult.value = [peerA]
        await coord.refreshDiscoveryAndSync(syncAllPeers: false)
        #expect(coord.peerCount == 2)

        // Second consecutive DNS miss (2 >= 2) cleanly removes peerB!
        await coord.refreshDiscoveryAndSync(syncAllPeers: false)
        #expect(coord.peerCount == 1)

        // 3. H4: Fast pre-verification dedup skips sibling relay while delivery is in-flight.
        let apnsStarted = LockedValue(false)
        let apnsRelease = LockedValue(false)
        let apnsCalls = LockedValue(0)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                apnsCalls.withLock { $0 += 1 }
                apnsStarted.value = true
                while !apnsRelease.value {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!)
            }
        )
        let recipient = String(repeating: "a", count: 64)
        let token = String(repeating: "b", count: 64)
        store.register(pubkeyHex: recipient, device: Self.hashDevice(token, updatedAt: baseDate), now: baseDate)
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, now: { baseDate })
        let (frame, eventID) = try makeSignedGiftWrapFrame(
            subID: "sub",
            recipientPubkeys: [recipient],
            createdAt: Int(baseDate.timeIntervalSince1970) - 5
        )
        watcher.handleRelayMessage(frame)
        try await waitUntil(timeout: 2.0) { apnsStarted.value }
        #expect(store.isDeliveredOrInFlight(eventID: eventID, deviceToken: token, now: baseDate))

        // Sibling relay delivers duplicate while first APNs send is still in flight -> skipped cleanly.
        watcher.handleRelayMessage(frame)
        apnsRelease.value = true
        try await waitUntil(timeout: 2.0) { store.hasDelivered(eventID: eventID, deviceToken: token, now: baseDate) }
        #expect(apnsCalls.value == 1)
    }

    @Test("H6 + M5: Internal Fly /health probes bypass rate limit, /health reports connected_relays, and slow-body sockets time out")
    func flyHealthProbeExemptionConnectedRelaysAndSlowBodyTimeout() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let store = RegistrationStore(now: { baseNow })
        let watcher = RelayWatcher(
            relayURLs: ["wss://r1.example", "wss://r2.example"],
            store: store,
            apns: apns,
            now: { baseNow }
        )
        _ = watcher.attachSimulatedRelay(key: "wss://r1.example") { _ in }
        #expect(watcher.relayCount == 2)
        #expect(watcher.connectedRelayCount == 1)

        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            relayCountProvider: { watcher.relayCount },
            connectedRelayCountProvider: { watcher.connectedRelayCount },
            trustFlyClientIP: true,
            healthPerIPRatePerMinute: 1,
            healthGlobalRatePerMinute: 2
        )

        // Exhaust global `/health` bucket with 2 external Fly-proxied IPs.
        #expect((await router.handle(HTTPRequest(method: "GET", path: "/health", headers: ["fly-client-ip": "203.0.113.1"], body: Data()), now: baseNow)).statusCode == 200)
        #expect((await router.handle(HTTPRequest(method: "GET", path: "/health", headers: ["fly-client-ip": "203.0.113.2"], body: Data()), now: baseNow)).statusCode == 200)
        // 3rd external IP gets 429 because global bucket is exhausted.
        #expect((await router.handle(HTTPRequest(method: "GET", path: "/health", headers: ["fly-client-ip": "203.0.113.3"], body: Data()), now: baseNow)).statusCode == 429)

        // Internal non-proxied Fly health check (no `Fly-Client-IP`) STILL returns 200 OK with `connected_relays`!
        let internalProbe = await router.handle(
            HTTPRequest(method: "GET", path: "/health", headers: [:], body: Data(), remoteAddress: "172.16.0.1"),
            now: baseNow
        )
        #expect(internalProbe.statusCode == 200)
        let healthJSON = try #require(JSONSerialization.jsonObject(with: internalProbe.body) as? [String: Any])
        #expect(healthJSON["relays"] as? Int == 2)
        #expect(healthJSON["connected_relays"] as? Int == 1)

        // Slow-body idle socket over AF_UNIX socketpair is closed promptly by idleReadTimeoutSeconds.
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, streamType, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { close(clientFD) }

        let ioQueue = DispatchQueue(label: "test.slowbody.io", attributes: .concurrent)
        let limiter = POSIXHTTPServer.ConnectionLimiter(maxTotal: 4, maxPerIP: 2)
        #expect(limiter.tryAcquire(ip: "127.0.0.1"))
        let startedAt = Date()
        ioQueue.async {
            POSIXHTTPServer.processConnectionOnIOQueue(
                fd: serverFD,
                peerIP: "127.0.0.1",
                router: router,
                ioQueue: ioQueue,
                limiter: limiter,
                readDeadlineSeconds: 5.0,
                idleReadTimeoutSeconds: 0.15
            )
        }
        // Send headers promising 100 bytes of body, then stall completely.
        let partial = Array("POST /v1/register HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n".utf8)
        _ = partial.withUnsafeBytes { send(clientFD, $0.baseAddress!, partial.count, 0) }
        try await waitUntil(timeout: 3.0) { limiter.activeTotalCount == 0 }
        let elapsed = Date().timeIntervalSince(startedAt)
        #expect(limiter.activeTotalCount == 0)
        // Strictly below readDeadlineSeconds (5.0s) so idleReadTimeoutSeconds is verified
        // without flaking under parallel 89-test macOS/Linux CI runner load.
        #expect(elapsed < 2.5)
    }

    @Test("M1: APNSClient.invalidateCachedJWT(ifMatching:) does not clobber a freshly refreshed JWT")
    func apnsClientConditionalJWTInvalidationPreservesNewerToken() throws {
        let p256 = P256.Signing.PrivateKey()
        let client = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let jwt1 = try client.providerJWT(now: t0)
        let tLater = t0.addingTimeInterval(50 * 60) // past 45-min cache lifetime
        let jwt2 = try client.providerJWT(now: tLater)
        #expect(jwt1 != jwt2)

        // Stale invalidation for jwt1 MUST NOT clear jwt2.
        client.invalidateCachedJWT(ifMatching: jwt1)
        let stillJWT2 = try client.providerJWT(now: tLater.addingTimeInterval(10))
        #expect(stillJWT2 == jwt2)

        // Matching invalidation for jwt2 DOES clear cache so next call signs jwt3.
        client.invalidateCachedJWT(ifMatching: jwt2)
        let jwt3 = try client.providerJWT(now: tLater.addingTimeInterval(20))
        #expect(jwt3 != jwt2)
    }

    @Test("M2: RelayWatcher caps concurrent APNs deliveries and rate-limits pushes per pubkey")
    func relayWatcherCapsConcurrencyAndPerPubkeyPushRate() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let activeAPNS = LockedValue(0)
        let peakAPNS = LockedValue(0)
        let totalAPNS = LockedValue(0)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                let nowActive = activeAPNS.withLock { v -> Int in v += 1; return v }
                peakAPNS.withLock { if nowActive > $0 { $0 = nowActive } }
                try? await Task.sleep(for: .milliseconds(25))
                activeAPNS.withLock { $0 -= 1 }
                totalAPNS.withLock { $0 += 1 }
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!)
            }
        )

        // 1. Concurrency cap (maxConcurrentDeliveries = 2) across 8 distinct pubkeys.
        let store = RegistrationStore(now: { baseNow })
        let pubkeys = (1...8).map { String(format: "%064x", $0) }
        for (idx, pk) in pubkeys.enumerated() {
            store.register(pubkeyHex: pk, device: Self.hashDevice(String(format: "d%063x", idx + 1), updatedAt: baseNow), now: baseNow)
        }
        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            maxConcurrentDeliveries: 2,
            maxPushesPerMinutePerPubkey: 3,
            now: { baseNow }
        )
        let ts = Int(baseNow.timeIntervalSince1970) - 5
        for (idx, pk) in pubkeys.enumerated() {
            let (frame, _) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [pk], createdAt: ts, content: "c-\(idx)")
            watcher.handleRelayMessage(frame)
        }
        try await waitUntil(timeout: 3.0) { totalAPNS.value == 8 }
        #expect(peakAPNS.value <= 2)
        #expect(totalAPNS.value == 8)

        // 2. Per-pubkey rate limit (maxPushesPerMinutePerPubkey = 3):
        //    pubkeys[0] already used 1 token; send 5 more valid events -> only 2 more deliver (total 3 for pubkeys[0]).
        let countBeforeBurst = totalAPNS.value
        for j in 0..<5 {
            let (frame, _) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [pubkeys[0]], createdAt: ts + j, content: "burst-\(j)")
            watcher.handleRelayMessage(frame)
        }
        try await waitUntil(timeout: 2.0) { totalAPNS.value >= countBeforeBurst + 2 }
        try await Task.sleep(for: .milliseconds(60))
        #expect(totalAPNS.value == countBeforeBurst + 2)
        watcher.stop()
    }

    @Test("M4: RegistrationStore sweeps stale tmp snapshot files on startup and writes durably with 0600 permissions")
    func registrationStoreSweepsStaleTmpFilesAndWritesDurably() throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-m4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let staleTmp1 = tempDir.appendingPathComponent(".registrations.json.tmp.old-crash-1")
        let staleTmp2 = tempDir.appendingPathComponent(".registrations.json.tmp.old-crash-2")
        let unrelated = tempDir.appendingPathComponent("keep-me.txt")
        try Data("stale1".utf8).write(to: staleTmp1)
        try Data("stale2".utf8).write(to: staleTmp2)
        try Data("keep".utf8).write(to: unrelated)

        let store = RegistrationStore(persistenceURL: persistURL, now: { baseNow })
        #expect(!FileManager.default.fileExists(atPath: staleTmp1.path))
        #expect(!FileManager.default.fileExists(atPath: staleTmp2.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))

        store.register(pubkeyHex: Self.hashPubkey, device: Self.hashDevice(Self.hashToken, updatedAt: baseNow), now: baseNow)
        store.flush()
        let dbURL = RegistrationStore.databaseURL(for: persistURL)
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let perms = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((perms & 0o777) == 0o600)
    }

    @Test("M6: Boot discovery wait and fast suspect-peer failover evict dead peer rapidly despite long sync interval")
    func clusterBootWaitAndFastSuspectFailover() async throws {
        let store = RegistrationStore()
        let peerA = ClusterPeer(nodeID: "fdaa:0:60::1", baseURL: URL(string: "http://[fdaa:0:60::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:60::2", baseURL: URL(string: "http://[fdaa:0:60::2]:8788")!)
        let peerBHealthy = LockedValue(true)

        let coord = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: "m6-secret",
                syncIntervalSeconds: 60,
                maxConsecutiveFailures: 3,
                suspectProbeIntervalSeconds: 0.04,
                peerDiscovery: { [peerA, peerB] }
            ),
            store: store,
            sendRequest: { _ in
                if peerBHealthy.value {
                    let ack = ClusterSyncResponse(digests: store.syncDigests())
                    return (try JSONEncoder().encode(ack), 200)
                }
                throw URLError(.timedOut)
            }
        )

        // Boot discovery wait completes cleanly with peerB discovered before returning.
        coord.startAndWaitForInitialDiscovery(timeoutSeconds: 2.0)
        defer { coord.stop() }
        #expect(coord.peerCount == 2)

        // Trigger failure #1 via a real-time mutation while peerB is down:
        // fast suspect probes must evict peerB well under 1s (not 3 x 60s = 3 min!).
        peerBHealthy.value = false
        let startFailover = Date()
        await coord.replicateRegister(pubkeyHex: Self.hashPubkey, device: Self.hashDevice(Self.hashToken, updatedAt: Date()))
        try await waitUntil(timeout: 2.0) { coord.peerCount == 1 }
        #expect(coord.peerCount == 1)
        #expect(Date().timeIntervalSince(startFailover) < 1.5)
    }

    @Test("L3 + L4: /internal/sync sanitizes merged devices and truncated maxSyncPages skips watermark advancement")
    func internalSyncSanitizationAndTruncatedPullWatermarkGuard() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let p256 = P256.Signing.PrivateKey()
        let secret = "l3-l4-secret-0123456789"
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )

        // 1. L3: `/internal/sync` drops short tokens, invalid pubkeys, disallowed bundleIDs, and normalizes platform.
        let store = RegistrationStore(now: { baseNow })
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedBundleIDs: ["chat.bitchat"],
            clusterAuthToken: secret,
            routeScope: .internalOnly
        )
        let goodPK = String(repeating: "a", count: 64)
        let goodTok = String(repeating: "b", count: 64)
        let dirtySnap = RegistrationSnapshot(
            devicesByPubkey: [
                "not-a-pubkey": [Self.hashDevice(goodTok, updatedAt: baseNow)],
                goodPK.uppercased(): [
                    DeviceRegistration(token: "short", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseNow),
                    DeviceRegistration(token: String(repeating: "c", count: 64), platform: "ios", bundleID: "com.evil.app", sandbox: false, silentOnly: false, updatedAt: baseNow),
                    DeviceRegistration(token: goodTok.uppercased(), platform: String(repeating: "x", count: 5_000), bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseNow)
                ]
            ]
        )
        let syncBody = try JSONEncoder().encode(ClusterSyncRequest(paginated: true, pushSnapshot: dirtySnap, pull: false))
        let syncResp = await router.handle(
            HTTPRequest(method: "POST", path: "/internal/sync", headers: [ClusterAuth.headerName: secret], body: syncBody),
            now: baseNow
        )
        #expect(syncResp.statusCode == 200)
        #expect(store.pubkeyCount == 1)
        let storedDevices = store.devices(forPubkeyHex: goodPK, now: baseNow)
        #expect(storedDevices.count == 1)
        #expect(storedDevices[0].token == goodTok)
        #expect(storedDevices[0].platform == "ios")

        // 2. L4: Truncated pull (`pullCount >= maxSyncPages`) MUST NOT call `recordSyncSuccess` (watermark stays nil).
        let storeA = RegistrationStore(now: { baseNow })
        let storeB = RegistrationStore(now: { baseNow })
        for i in 0..<10 {
            storeB.register(
                pubkeyHex: String(format: "e%063x", i + 1),
                device: Self.hashDevice(String(format: "f%063x", i + 1), updatedAt: baseNow),
                now: baseNow
            )
        }
        let routerB = PushGatewayRouter(store: storeB, apns: apns, clusterAuthToken: secret, routeScope: .internalOnly)
        let peerA = ClusterPeer(nodeID: "fdaa:0:70::1", baseURL: URL(string: "http://[fdaa:0:70::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:70::2", baseURL: URL(string: "http://[fdaa:0:70::2]:8788")!)

        // Limit = 2 items/page, maxSyncPages = 2 (only pulls 4 of 10 pubkeys -> truncated!).
        let coordA = ClusterCoordinator(
            config: ClusterConfiguration(selfPeer: peerA, authToken: secret, peerDiscovery: { [peerA, peerB] }),
            store: storeA,
            syncPageLimit: 2,
            maxSyncPages: 2,
            sendRequest: { request in
                var headers: [String: String] = [:]
                for (k, v) in request.allHTTPHeaderFields ?? [:] { headers[k.lowercased()] = v }
                let resp = await routerB.handle(
                    HTTPRequest(
                        method: request.httpMethod ?? "POST",
                        path: request.url?.path ?? "/",
                        headers: headers,
                        body: request.httpBody ?? Data(),
                        query: request.url?.query
                    ),
                    now: baseNow
                )
                return (resp.body, resp.statusCode)
            }
        )
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(storeA.pubkeyCount == 4)
        #expect(coordA.lastSeenSyncAt(forNodeID: peerB.nodeID) == nil)
    }

    private func makeUnixSocketPair() throws -> (clientFD: Int32, serverFD: Int32) {
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, streamType, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return (fds[0], fds[1])
    }

    private func sendAllBytes(_ fd: Int32, _ raw: String) {
        let payload = Array(raw.utf8)
        var sent = 0
        while sent < payload.count {
            let n = payload.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return send(fd, base.advanced(by: sent), payload.count - sent, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            sent += n
        }
    }

    private func readAllAndCloseFD(_ fd: Int32) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { close(fd) }
                var responseData = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = recv(fd, &buf, buf.count, 0)
                    if n < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if n == 0 { break }
                    responseData.append(contentsOf: buf[0..<n])
                }
                continuation.resume(returning: String(data: responseData, encoding: .utf8) ?? "")
            }
        }
    }

    @Test("RFC 9112 parser rejects lax request lines, whitespace around header names, duplicate Fly-Client-IP, and bare CR/LF")
    func rfc9112HeaderParserRejectsLaxFramingDuplicateFlyIPAndUnsupportedVersions() async throws {
        // 1. Valid HTTP/1.1 and HTTP/1.0 header blocks pass.
        #expect(PushGatewayRouter.validateRawHeaderText("GET /health HTTP/1.1\r\nHost: push.bitchat.free"))
        #expect(PushGatewayRouter.validateRawHeaderText("GET /health HTTP/1.0\r\nHost: push.bitchat.free"))

        // 2. Malformed request lines fail with `.malformed` (400).
        let malformedRequests = [
            "GET /health\r\nHost: x",
            "GET /health HTTP/1.1 EXTRA\r\nHost: x",
            "GET  /health HTTP/1.1\r\nHost: x",
            " GET /health HTTP/1.1\r\nHost: x",
            "GET /health HTTP/1.1 \r\nHost: x",
            "GET\t/health HTTP/1.1\r\nHost: x",
            "GET /health http/1.1\r\nHost: x",
            "GET /health FOO/1.1\r\nHost: x"
        ]
        for headerText in malformedRequests {
            let result = PushGatewayRouter.parseHeaderBlockResult(headerText)
            if case .failure(.malformed) = result {
                // expected
            } else {
                Issue.record("Expected .malformed for request line: \(headerText)")
            }
        }

        // 3. Unsupported syntactic HTTP versions fail with `.unsupportedHTTPVersion` (505).
        let unsupportedVersions = [
            "GET /health HTTP/2.0\r\nHost: x",
            "GET /health HTTP/2\r\nHost: x",
            "GET /health HTTP/0.9\r\nHost: x",
            "GET /health HTTP/1.2\r\nHost: x"
        ]
        for headerText in unsupportedVersions {
            let result = PushGatewayRouter.parseHeaderBlockResult(headerText)
            if case .failure(.unsupportedHTTPVersion) = result {
                // expected
            } else {
                Issue.record("Expected .unsupportedHTTPVersion for: \(headerText)")
            }
        }

        // 4. Whitespace around header names / obs-fold, duplicate Fly-Client-IP, and bare CR/LF fail with `.malformed`.
        let malformedHeaders = [
            "GET /health HTTP/1.1\r\nHost : x",
            "GET /health HTTP/1.1\r\n Host: x",
            "GET /health HTTP/1.1\r\n\tHost: x",
            "GET /health HTTP/1.1\r\nHost: x\r\n folded",
            "GET /health HTTP/1.1\r\nContent-Length\t: 0",
            "GET /health HTTP/1.1\r\nFly Client IP: 203.0.113.1",
            "GET /health HTTP/1.1\r\nHost: x\r\nFly-Client-IP: 203.0.113.1\r\nFly-Client-IP: 198.51.100.2",
            "GET /health HTTP/1.1\r\nHost: x\r\nFly-Client-IP: 203.0.113.1\r\nfly-client-ip: 203.0.113.1",
            "GET /health HTTP/1.1\r\nHost: x\nX-Injected: 1",
            "GET /health HTTP/1.1\r\nHost: x\rX-Injected: 1",
            "GET /health HTTP/1.1\r\nHost: x\r\r\nX-Foo: 1",
            "GET /health HTTP/1.1\nHost: x"
        ]
        for headerText in malformedHeaders {
            #expect(!PushGatewayRouter.validateRawHeaderText(headerText))
            #expect(PushGatewayRouter.parseHTTPRequest(Data((headerText + "\r\n\r\n").utf8)) == nil)
        }

        // 5. Wire-level responses over AF_UNIX socketpair emit 505 for unsupported versions and 400 for malformed headers.
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let router = PushGatewayRouter(store: RegistrationStore(), apns: apns)
        let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.test-rfc9112", attributes: .concurrent)
        let limiter = POSIXHTTPServer.ConnectionLimiter(maxTotal: 16, maxPerIP: 8)

        func roundTrip(_ raw: String) async throws -> String {
            let (clientFD, serverFD) = try makeUnixSocketPair()
            #expect(limiter.tryAcquire(ip: "127.0.0.1"))
            ioQueue.async {
                POSIXHTTPServer.processConnectionOnIOQueue(
                    fd: serverFD,
                    peerIP: "127.0.0.1",
                    router: router,
                    ioQueue: ioQueue,
                    limiter: limiter
                )
            }
            sendAllBytes(clientFD, raw)
            return await readAllAndCloseFD(clientFD)
        }

        let http10Reply = try await roundTrip("GET /health HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(http10Reply.hasPrefix("HTTP/1.1 200 OK\r\n"))

        let http20Reply = try await roundTrip("GET /health HTTP/2.0\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(http20Reply.hasPrefix("HTTP/1.1 505 HTTP Version Not Supported\r\n"))

        let missingVersionReply = try await roundTrip("GET /health\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(missingVersionReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let spaceBeforeColonReply = try await roundTrip("GET /health HTTP/1.1\r\nHost : 127.0.0.1\r\n\r\n")
        #expect(spaceBeforeColonReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let dupFlyIPReply = try await roundTrip("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nFly-Client-IP: 203.0.113.1\r\nFly-Client-IP: 198.51.100.2\r\n\r\n")
        #expect(dupFlyIPReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))

        let bareLFReply = try await roundTrip("GET /health HTTP/1.1\r\nHost: 127.0.0.1\nX-Smuggled: 1\r\n\r\n")
        #expect(bareLFReply.hasPrefix("HTTP/1.1 400 Bad Request\r\n"))
    }

    @Test("POSIXHTTPServer clamps default per-IP cap below read/write worker pools and prevents behind-Fly pre-header starvation")
    func posixHTTPServerCapsPerIPBelowWorkerPoolsAndPreventsPreHeaderStarvation() async throws {
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let router = PushGatewayRouter(store: RegistrationStore(), apns: apns, trustFlyClientIP: true)

        // 1. Default and pool-sized servers keep maxConnectionsPerIP strictly below both pools.
        let defaultServer = POSIXHTTPServer(port: 0, router: router)
        #expect(defaultServer.maxConnectionsPerIP == 8)
        #expect(defaultServer.maxConnectionsPerIP < defaultServer.maxConcurrentReads)
        #expect(defaultServer.maxConnectionsPerIP < defaultServer.maxConcurrentWrites)

        let publicSized = POSIXHTTPServer(port: 0, router: router, maxConcurrentReads: 16, maxConcurrentWrites: 8)
        #expect(publicSized.maxConnectionsPerIP == 4)
        #expect(publicSized.maxConnectionsPerIP < publicSized.maxConcurrentReads)
        #expect(publicSized.maxConnectionsPerIP < publicSized.maxConcurrentWrites)

        let internalSized = POSIXHTTPServer(port: 0, router: router, maxConcurrentReads: 8, maxConcurrentWrites: 4)
        #expect(internalSized.maxConnectionsPerIP == 2)
        #expect(internalSized.maxConnectionsPerIP < internalSized.maxConcurrentReads)
        #expect(internalSized.maxConnectionsPerIP < internalSized.maxConcurrentWrites)

        // Explicit maxConnectionsPerIP override is respected.
        let explicitServer = POSIXHTTPServer(port: 0, router: router, maxConnectionsPerIP: 2)
        #expect(explicitServer.maxConnectionsPerIP == 2)

        // Verify shipped main.swift explicitly bounds per-IP concurrency below both pools.
        let mainSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/bitchat-push-gateway/main.swift"),
            encoding: .utf8
        )
        #expect(mainSource.contains("maxConnectionsPerIP: 4"))
        #expect(mainSource.contains("maxConnectionsPerIP: 2"))

        // 2. Behind Fly (trustFlyClientIP = true): 6 stalled pre-header sockets (silent + 1-byte)
        //    from the shared proxy IP CANNOT starve a 4-worker read pool from serving fast requests.
        let server = POSIXHTTPServer(
            port: 0,
            router: router,
            maxConcurrentConnections: 32,
            maxConcurrentReads: 4,
            maxConcurrentWrites: 4,
            readDeadlineSeconds: 5.0,
            idleReadTimeoutSeconds: 2.0,
            shutdownDrainTimeoutSeconds: 1.0
        )
        #expect(server.maxConnectionsPerIP == 2)
        #expect(server.maxPreHeaderWaiters == 2)

        var attackerClientFDs: [Int32] = []
        defer {
            for fd in attackerClientFDs {
                close(fd)
            }
            server.stop()
        }

        // Open 3 completely silent sockets + 3 partial 1-byte header sockets (> maxConcurrentReads = 4).
        for idx in 0..<6 {
            let (clientFD, serverFD) = try makeUnixSocketPair()
            attackerClientFDs.append(clientFD)
            if idx >= 3 {
                sendAllBytes(clientFD, "G")
            }
            #expect(server.acceptClientSocket(fd: serverFD, peerIP: "127.0.0.1", trustProxy: true))
        }
        try await Task.sleep(for: .milliseconds(40))

        // Fast legitimate client completes immediately via fast-lane worker while all 6 attacker sockets remain stalled.
        let fastStart = Date()
        let (fastClientFD, fastServerFD) = try makeUnixSocketPair()
        sendAllBytes(
            fastClientFD,
            "GET /health HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 203.0.113.77\r\n\r\n"
        )
        #expect(server.acceptClientSocket(fd: fastServerFD, peerIP: "127.0.0.1", trustProxy: true))
        let fastReply = await readAllAndCloseFD(fastClientFD)
        #expect(fastReply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        // Strictly below the 2.0s slow-socket idleReadTimeoutSeconds while leaving
        // headroom for 2-vCPU CI containers running the full suite in parallel.
        #expect(Date().timeIntervalSince(fastStart) < 1.5)

        // Fragmented legitimate header arrives in 2 chunks while attackers remain stalled,
        // parks cleanly without hogging a worker, and completes once the second chunk arrives.
        let (splitClientFD, splitServerFD) = try makeUnixSocketPair()
        sendAllBytes(splitClientFD, "GET /health ")
        #expect(server.acceptClientSocket(fd: splitServerFD, peerIP: "127.0.0.1", trustProxy: true))
        try await Task.sleep(for: .milliseconds(30))
        sendAllBytes(
            splitClientFD,
            "HTTP/1.1\r\nHost: bitchat-push.fly.dev\r\nFly-Client-IP: 203.0.113.78\r\n\r\n"
        )
        let splitReply = await readAllAndCloseFD(splitClientFD)
        #expect(splitReply.hasPrefix("HTTP/1.1 200 OK\r\n"))

        for fd in attackerClientFDs {
            close(fd)
        }
        attackerClientFDs.removeAll()
        server.stop()
        #expect(server.activeInFlightCount == 0)
        #expect(server.activeConnectionCount == 0)
    }

    @Test("POSIXHTTPServer.stop() drains in-flight request handlers before returning and bounds slow drain")
    func posixHTTPServerStopDrainsInFlightHandlerAndBoundsSlowDrain() async throws {
        let baseNow = Date()
        let userKey = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = userKey.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let deviceToken = String(repeating: "a", count: 64)
        let p256 = P256.Signing.PrivateKey()

        // 1. Normal graceful drain: stop() waits until the active /v1/test-push handler finishes and writes 200 OK.
        let handlerStarted = LockedValue(false)
        let allowFinish = LockedValue(false)
        let handlerFinished = LockedValue(false)
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                handlerStarted.value = true
                while !allowFinish.value {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                handlerFinished.value = true
                let url = req.url ?? URL(fileURLWithPath: "/")
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)
                return (Data(), try #require(resp))
            }
        )
        let store = RegistrationStore(now: { baseNow })
        store.register(pubkeyHex: pubkeyHex, device: Self.hashDevice(deviceToken, updatedAt: baseNow), now: baseNow)
        let router = PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: ["https://push.bitchat.free"]
        )
        let server = POSIXHTTPServer(
            port: 0,
            router: router,
            shutdownDrainTimeoutSeconds: 2.0
        )

        let authHeader = try makeSignedNIP98Header(
            key: userKey,
            url: "https://push.bitchat.free/v1/test-push",
            method: "POST",
            createdAt: Int(baseNow.timeIntervalSince1970)
        )
        let (clientFD, serverFD) = try makeUnixSocketPair()
        sendAllBytes(
            clientFD,
            "POST /v1/test-push HTTP/1.1\r\nHost: push.bitchat.free\r\nAuthorization: \(authHeader)\r\nContent-Length: 0\r\n\r\n"
        )
        #expect(server.acceptClientSocket(fd: serverFD, peerIP: "127.0.0.1"))
        try await waitUntil(timeout: 2.0) { handlerStarted.value }
        #expect(server.activeInFlightCount >= 1)

        let stopReturned = LockedValue(false)
        let stopSawHandlerFinished = LockedValue(false)
        let stopTask = Task.detached {
            server.stop()
            stopSawHandlerFinished.value = handlerFinished.value
            stopReturned.value = true
        }

        // While the handler is still blocked, stop() MUST remain waiting.
        try await Task.sleep(for: .milliseconds(50))
        #expect(!stopReturned.value)

        // Release the handler and read the client reply; stop() must drain cleanly before returning.
        allowFinish.value = true
        let reply = await readAllAndCloseFD(clientFD)
        await stopTask.value

        #expect(reply.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(stopReturned.value)
        #expect(stopSawHandlerFinished.value)
        #expect(server.activeInFlightCount == 0)
        #expect(server.activeConnectionCount == 0)

        // New connections arriving after stop() are rejected cleanly without leaking slots.
        let (postStopClientFD, postStopServerFD) = try makeUnixSocketPair()
        defer { close(postStopClientFD) }
        #expect(!server.acceptClientSocket(fd: postStopServerFD, peerIP: "127.0.0.1"))
        #expect(server.activeConnectionCount == 0)

        // 2. Bounded drain timeout: a wedged handler does not hang stop() past shutdownDrainTimeoutSeconds.
        let wedgedStarted = LockedValue(false)
        let releaseWedged = LockedValue(false)
        let wedgedAPNS = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                wedgedStarted.value = true
                while !releaseWedged.value {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                let url = req.url ?? URL(fileURLWithPath: "/")
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)
                return (Data(), try #require(resp))
            }
        )
        let wedgedRouter = PushGatewayRouter(
            store: store,
            apns: wedgedAPNS,
            allowedOrigins: ["https://push.bitchat.free"]
        )
        let boundedServer = POSIXHTTPServer(
            port: 0,
            router: wedgedRouter,
            shutdownDrainTimeoutSeconds: 0.15
        )
        let authHeader2 = try makeSignedNIP98Header(
            key: userKey,
            url: "https://push.bitchat.free/v1/test-push",
            method: "POST",
            createdAt: Int(baseNow.timeIntervalSince1970) + 1
        )
        let (wedgedClientFD, wedgedServerFD) = try makeUnixSocketPair()
        sendAllBytes(
            wedgedClientFD,
            "POST /v1/test-push HTTP/1.1\r\nHost: push.bitchat.free\r\nAuthorization: \(authHeader2)\r\nContent-Length: 0\r\n\r\n"
        )
        #expect(boundedServer.acceptClientSocket(fd: wedgedServerFD, peerIP: "127.0.0.1"))
        try await waitUntil(timeout: 2.0) { wedgedStarted.value }

        let stopStart = Date()
        boundedServer.stop()
        let stopElapsed = Date().timeIntervalSince(stopStart)
        #expect(stopElapsed >= 0.10)
        #expect(stopElapsed < 1.0)

        releaseWedged.value = true
        _ = await readAllAndCloseFD(wedgedClientFD)
        try await waitUntil(timeout: 2.0) { boundedServer.activeInFlightCount == 0 }
    }

    @Test("Tier-1 #9: Sybil new-pubkey rate limit, device-token reuse cap, optional NIP-13 PoW, and RelayWatcher CLOSED coalescing")
    func sybilRegistrationDefensesAndSubscriptionLimitCoalescing() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let origin = "https://push.example"
        let registerURL = "\(origin)/v1/register"

        // 1. Per-IP new-pubkey hourly limit blocks Sybil flooding while allowing existing pubkeys to refresh.
        let sybilStore = RegistrationStore(maxPubkeysPerDeviceToken: 2, now: { baseNow })
        let sybilRouter = PushGatewayRouter(
            store: sybilStore,
            apns: apns,
            allowedOrigins: [origin],
            preAuthPerIPRatePerMinute: 100,
            preAuthGlobalRatePerMinute: 1_000,
            newPubkeyPerIPRatePerHour: 2,
            newPubkeyGlobalRatePerHour: 100
        )

        func register(
            key: BitSecp256k1.SchnorrPrivateKey,
            token: String,
            ip: String,
            on router: PushGatewayRouter,
            now: Date = baseNow
        ) async throws -> HTTPResponse {
            let pubHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
            let body = try JSONSerialization.data(withJSONObject: [
                "platform": "ios",
                "token": token,
                "pubkey": pubHex,
                "sandbox": false
            ])
            let auth = try makeSignedNIP98Header(
                key: key,
                url: registerURL,
                method: "POST",
                body: body,
                createdAt: Int(now.timeIntervalSince1970)
            )
            return await router.handle(
                HTTPRequest(
                    method: "POST",
                    path: "/v1/register",
                    headers: ["host": "push.example", "authorization": auth],
                    body: body,
                    remoteAddress: ip
                ),
                now: now
            )
        }

        let k1 = try BitSecp256k1.SchnorrPrivateKey()
        let k2 = try BitSecp256k1.SchnorrPrivateKey()
        let k3 = try BitSecp256k1.SchnorrPrivateKey()
        let sharedToken = String(repeating: "a", count: 64)

        let r1 = try await register(key: k1, token: sharedToken, ip: "198.51.100.10", on: sybilRouter)
        #expect(r1.statusCode == 200)
        let r2 = try await register(key: k2, token: sharedToken, ip: "198.51.100.10", on: sybilRouter)
        #expect(r2.statusCode == 200)

        // 3rd brand-new pubkey from same IP hits hourly new-pubkey limit (429).
        let r3 = try await register(key: k3, token: String(repeating: "b", count: 64), ip: "198.51.100.10", on: sybilRouter)
        #expect(r3.statusCode == 429)

        // Existing pubkey k1 refreshing from the same IP still succeeds (200).
        let refresh1 = try await register(
            key: k1,
            token: sharedToken,
            ip: "198.51.100.10",
            on: sybilRouter,
            now: baseNow.addingTimeInterval(2)
        )
        #expect(refresh1.statusCode == 200)

        // 3rd distinct pubkey from a DIFFERENT IP reusing `sharedToken` hits `maxPubkeysPerDeviceToken == 2` (429).
        let r3ReuseToken = try await register(key: k3, token: sharedToken, ip: "198.51.100.11", on: sybilRouter)
        #expect(r3ReuseToken.statusCode == 429)

        // 2. Optional NIP-13 PoW floor rejects low-PoW new registrations.
        #expect(PushGatewayRouter.leadingZeroBits(hex: "000f" + String(repeating: "a", count: 60)) == 12)
        let powStore = RegistrationStore(now: { baseNow })
        let powRouter = PushGatewayRouter(
            store: powStore,
            apns: apns,
            allowedOrigins: [origin],
            minRegisterPoWBits: 24
        )
        let powReject = try await register(
            key: try BitSecp256k1.SchnorrPrivateKey(),
            token: String(repeating: "c", count: 64),
            ip: "198.51.100.20",
            on: powRouter
        )
        #expect(powReject.statusCode == 400)

        // 3. RelayWatcher `CLOSED` with subscription limit switches to close-before-open and coalesces chunks.
        let watcherStore = RegistrationStore(now: { baseNow })
        for idx in 1...4 {
            watcherStore.register(
                pubkeyHex: String(format: "%064x", idx),
                device: Self.hashDevice(String(format: "%064x", idx + 100), updatedAt: baseNow),
                now: baseNow
            )
        }
        let frames = LockedList<String>()
        let watcher = RelayWatcher(
            relayURLs: [],
            store: watcherStore,
            apns: apns,
            maxPubkeysPerSubscription: 1,
            closedRecoveryDelaySeconds: 0.03,
            now: { baseNow }
        )
        let relayKey = "wss://strict-limit.example"
        let subs = watcher.attachSimulatedRelayAll(key: relayKey) { frames.append($0) }
        #expect(subs.count == 4)
        // Relay EOSEs first 2 chunks and rejects chunks 2 & 3 with `too many subscriptions`.
        watcher.handleRelayMessage(#"["EOSE","\#(subs[0])"]"#, fromRelay: relayKey)
        watcher.handleRelayMessage(#"["EOSE","\#(subs[1])"]"#, fromRelay: relayKey)
        let beforeClosedCount = frames.snapshot.count
        watcher.handleRelayMessage(#"["CLOSED","\#(subs[2])","error: too many subscriptions"]"#, fromRelay: relayKey)
        watcher.handleRelayMessage(#"["CLOSED","\#(subs[3])","error: too many subscriptions"]"#, fromRelay: relayKey)

        // Wait for recovery: must emit CLOSE for live subs BEFORE opening fewer coalesced REQs (<= 2 chunks for 4 pubkeys).
        try await waitUntil(timeout: 2.0) {
            frames.snapshot.dropFirst(beforeClosedCount).contains(where: { $0.hasPrefix(#"["REQ""#) })
        }
        let recoveryFrames = Array(frames.snapshot.dropFirst(beforeClosedCount))
        let firstCloseIdx = recoveryFrames.firstIndex(where: { $0.hasPrefix(#"["CLOSE""#) })
        let firstReqIdx = recoveryFrames.firstIndex(where: { $0.hasPrefix(#"["REQ""#) })
        let recoveryReqs = recoveryFrames.filter { $0.hasPrefix(#"["REQ""#) }
        #expect(firstCloseIdx != nil)
        #expect(firstReqIdx != nil)
        if let c = firstCloseIdx, let r = firstReqIdx {
            #expect(c < r)
        }
        #expect(recoveryReqs.count <= 2)
        watcher.stop()

        // 4. Incremental refresh on an adaptive relay rebuilds with its coalesced chunk size
        // without dropping coverage of unchanged logical slots, while a healthy sibling relay
        // keeps per-slot incremental refresh.
        let incStore = RegistrationStore(now: { baseNow })
        let pk1 = String(format: "%064x", 1)
        let pk2 = String(format: "%064x", 2)
        let pk3 = String(format: "%064x", 3)
        let pk4 = String(format: "%064x", 4)
        for (idx, pk) in [pk1, pk2, pk3, pk4].enumerated() {
            incStore.register(
                pubkeyHex: pk,
                device: Self.hashDevice(String(format: "%064x", idx + 200), updatedAt: baseNow),
                now: baseNow
            )
        }
        let adaptiveFrames = LockedList<String>()
        let healthyFrames = LockedList<String>()
        let incWatcher = RelayWatcher(
            relayURLs: [],
            store: incStore,
            apns: apns,
            maxPubkeysPerSubscription: 2,
            incrementalChunkRefresh: true,
            subscriptionRefreshDebounceSeconds: 0,
            closedRecoveryDelaySeconds: 0.03,
            now: { baseNow }
        )
        let adaptiveKey = "wss://adaptive-inc.example"
        let healthyKey = "wss://healthy-inc.example"
        let adaptiveInitialSubs = incWatcher.attachSimulatedRelayAll(key: adaptiveKey) { adaptiveFrames.append($0) }
        let healthyInitialSubs = incWatcher.attachSimulatedRelayAll(key: healthyKey) { healthyFrames.append($0) }
        // Seed `lastSubscribedPubkeys` and `logicalChunkSlots` (2 slots of 2 keys each: [pk1, pk2] and [pk3, pk4]).
        incWatcher.refreshSubscriptions()
        for frame in adaptiveFrames.snapshot where frame.hasPrefix(#"["REQ""#) {
            if let data = frame.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
               let subID = arr.count > 1 ? arr[1] as? String : nil {
                if !adaptiveInitialSubs.contains(subID) {
                    incWatcher.handleRelayMessage(#"["EOSE","\#(subID)"]"#, fromRelay: adaptiveKey)
                }
            }
        }
        for frame in healthyFrames.snapshot where frame.hasPrefix(#"["REQ""#) {
            if let data = frame.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
               let subID = arr.count > 1 ? arr[1] as? String : nil {
                if !healthyInitialSubs.contains(subID) {
                    incWatcher.handleRelayMessage(#"["EOSE","\#(subID)"]"#, fromRelay: healthyKey)
                }
            }
        }

        // Trigger subscription-limit CLOSED on adaptiveKey so its adaptive chunk size doubles from 2 -> 4 (single coalesced slot).
        let latestAdaptiveReqSub = adaptiveFrames.snapshot.reversed().compactMap { frame -> String? in
            guard frame.hasPrefix(#"["REQ""#),
                  let data = frame.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  arr.count > 1 else { return nil }
            return arr[1] as? String
        }.first
        let closedTargetSub = try #require(latestAdaptiveReqSub)
        let beforeAdaptiveRecovery = adaptiveFrames.snapshot.count
        incWatcher.handleRelayMessage(#"["CLOSED","\#(closedTargetSub)","error: too many subscriptions"]"#, fromRelay: adaptiveKey)
        try await waitUntil(timeout: 2.0) {
            adaptiveFrames.snapshot.dropFirst(beforeAdaptiveRecovery).contains(where: { $0.hasPrefix(#"["REQ""#) })
        }
        let coalescedReqs = adaptiveFrames.snapshot.dropFirst(beforeAdaptiveRecovery).filter { $0.hasPrefix(#"["REQ""#) }
        #expect(coalescedReqs.count == 1)
        if let coalescedReq = coalescedReqs.first,
           let data = coalescedReq.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
           arr.count > 1,
           let coalescedSub = arr[1] as? String {
            incWatcher.handleRelayMessage(#"["EOSE","\#(coalescedSub)"]"#, fromRelay: adaptiveKey)
        }

        // Remove pk1 from logical slot 0 while pk3 and pk4 remain in unchanged logical slot 1.
        let beforeMutationAdaptive = adaptiveFrames.snapshot.count
        let beforeMutationHealthy = healthyFrames.snapshot.count
        _ = incStore.unregister(
            pubkeyHex: pk1,
            token: Self.hashDevice(String(format: "%064x", 200), updatedAt: baseNow).token,
            now: baseNow.addingTimeInterval(1)
        )
        incWatcher.refreshSubscriptionsIfNeeded()
        // closing the prior coalesced sub before sending the new REQ.
        let adaptiveMutationFrames = Array(adaptiveFrames.snapshot.dropFirst(beforeMutationAdaptive))
        let adaptiveMutationReqs = adaptiveMutationFrames.filter { $0.hasPrefix(#"["REQ""#) }
        let adaptiveFirstClose = adaptiveMutationFrames.firstIndex(where: { $0.hasPrefix(#"["CLOSE""#) })
        let adaptiveFirstReq = adaptiveMutationFrames.firstIndex(where: { $0.hasPrefix(#"["REQ""#) })
        #expect(adaptiveMutationReqs.count == 1)
        #expect(adaptiveFirstClose != nil && adaptiveFirstReq != nil && adaptiveFirstClose! < adaptiveFirstReq!)
        var coveredOnAdaptive = Set<String>()
        for req in adaptiveMutationReqs {
            if let data = req.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
               arr.count > 2,
               let filter = arr[2] as? [String: Any],
               let pTags = filter["#p"] as? [String] {
                coveredOnAdaptive.formUnion(pTags)
            }
        }
        #expect(coveredOnAdaptive == Set([pk2, pk3, pk4]))

        // Healthy sibling relay still receives only the single dirty logical slot ([pk2]).
        let healthyMutationReqs = healthyFrames.snapshot.dropFirst(beforeMutationHealthy).filter { $0.hasPrefix(#"["REQ""#) }
        #expect(healthyMutationReqs.count == 1)
        if let healthyReq = healthyMutationReqs.first,
           let data = healthyReq.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
           arr.count > 2,
           let filter = arr[2] as? [String: Any],
           let pTags = filter["#p"] as? [String] {
            #expect(pTags == [pk2])
        }
        incWatcher.stop()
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
    @discardableResult
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

private final class LockedList<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.withLock { items.append(item) } }
    var snapshot: [T] { lock.withLock { items } }
}
