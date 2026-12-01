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
        let frame = try #require(String(bytes: frameData, encoding: .utf8))
        return (frame, id)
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
        let nowEpoch = Int(Date().timeIntervalSince1970)
        let (frame, _) = try makeSignedGiftWrapFrame(subID: "sub", recipientPubkeys: [pubkeyHex], createdAt: nowEpoch)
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
        #expect(sentFrames.snapshot.last == #"["CLOSE","bitchat-push-1059-1"]"#)

        // Calling sweep again with no further change must not emit redundant frames.
        watcher.sweepExpiredAndRefreshIfNeeded()
        #expect(sentFrames.snapshot.count == 2)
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
        let (preEOSEFrame, _) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: freshTS, content: "old-pre-eose")
        watcher.handleRelayMessage(preEOSEFrame, fromRelay: relayKey)
        try await Task.sleep(for: .milliseconds(60))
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
        try await Task.sleep(for: .milliseconds(80))
        #expect(Set(deliveredEventIDs.snapshot) == Set([liveFreshID, live47hID]))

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
        let sub2 = "bitchat-push-1059-2"
        #expect(sentToRelay.snapshot.last?.contains(sub2) == true)

        let (sub2BacklogFrame, sub2BacklogID) = try makeSignedGiftWrapFrame(subID: sub2, recipientPubkeys: [pubkeyB], createdAt: freshTS, content: "sub2-backlog")
        let (sub1StillLiveFrame, sub1StillLiveID) = try makeSignedGiftWrapFrame(subID: sub1, recipientPubkeys: [pubkeyA], createdAt: freshTS, content: "sub1-still-live")
        watcher.handleRelayMessage(sub2BacklogFrame, fromRelay: relayKey)
        watcher.handleRelayMessage(sub1StillLiveFrame, fromRelay: relayKey)
        try await Task.sleep(for: .milliseconds(60))
        #expect(deliveredEventIDs.snapshot.contains(sub1StillLiveID))
        #expect(!deliveredEventIDs.snapshot.contains(sub2BacklogID))

        // EOSE on sub2 promotes sub2 and closes sub1.
        watcher.handleRelayMessage(#"["EOSE","\#(sub2)"]"#, fromRelay: relayKey)
        #expect(sentToRelay.snapshot.last == #"["CLOSE","\#(sub1)"]"#)

        let (sub2LiveFrame, sub2LiveID) = try makeSignedGiftWrapFrame(subID: sub2, recipientPubkeys: [pubkeyB], createdAt: freshTS, content: "sub2-live")
        watcher.handleRelayMessage(sub2LiveFrame, fromRelay: relayKey)
        try await Task.sleep(for: .milliseconds(60))
        #expect(deliveredEventIDs.snapshot.contains(sub2LiveID))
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

        // Reloading from disk after a Fly restart remembers already-pushed event IDs.
        let reloaded = RegistrationStore(persistenceURL: persistURL, now: { clock.value })
        #expect(!reloaded.markEventSeenIfNew("evt-persisted-1", now: baseDate))

        // Cluster anti-entropy snapshot sync transfers seenEventIDs to failover peers.
        let storeB = RegistrationStore(now: { clock.value })
        _ = storeB.merge(snapshot: reloaded.snapshot(now: baseDate), now: baseDate)
        #expect(!storeB.markEventSeenIfNew("evt-persisted-1", now: baseDate))

        // After seenEventTTL (72h), old seen markers expire cleanly.
        let afterTTL = baseDate.addingTimeInterval(RegistrationStore.defaultSeenEventTTL + 60)
        clock.value = afterTTL
        #expect(reloaded.markEventSeenIfNew("evt-persisted-1", now: afterTTL))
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
                "token": String(format: "aa%014x", idx + 1),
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

        // Wait briefly for async 6PN replication tasks to land on `fra` and `sin`.
        try await Task.sleep(for: .milliseconds(80))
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
        try await Task.sleep(for: .milliseconds(80))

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
        try await Task.sleep(for: .milliseconds(80))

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
            "token": String(format: "aa%014x", 1),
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
        try await Task.sleep(for: .milliseconds(80))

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
            "token": String(format: "aa%014x", 2),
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
        try await Task.sleep(for: .milliseconds(80))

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
        let deadline = Date().addingTimeInterval(2.0)
        while delivered.snapshot.count < 1 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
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

        // Disallowed bundle_id -> 400
        let badBundleBody = try JSONSerialization.data(withJSONObject: ["token": "deadbeef01020304", "pubkey": pub1, "bundle_id": "com.attacker.evil\r\nX-Inject: 1"])
        let badBundleAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/register", method: "POST", body: badBundleBody, createdAt: Int(baseNow.timeIntervalSince1970) + 1)
        let badBundleResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": badBundleAuth], body: badBundleBody), now: baseNow)
        #expect(badBundleResp.statusCode == 400)

        // Valid registration -> 200
        let goodBody = try JSONSerialization.data(withJSONObject: ["token": "deadbeef01020304", "pubkey": pub1, "bundle_id": "chat.bitchat"])
        let goodAuth = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/register", method: "POST", body: goodBody, createdAt: Int(baseNow.timeIntervalSince1970) + 2)
        let goodResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": goodAuth], body: goodBody), now: baseNow)
        #expect(goodResp.statusCode == 200)

        // Exact NIP-98 replay -> 401
        let replayResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": goodAuth], body: goodBody), now: baseNow)
        #expect(replayResp.statusCode == 401)

        // Second user exceeds maxPubkeys (1) -> 503 (enforced atomically inside RegistrationStore)
        let user2 = try BitSecp256k1.SchnorrPrivateKey()
        let pub2 = user2.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let user2Body = try JSONSerialization.data(withJSONObject: ["token": "deadbeef090a0b0c", "pubkey": pub2, "bundle_id": "chat.bitchat"])
        let user2Auth = try makeSignedNIP98Header(key: user2, url: "https://push.bitchat.free/v1/register", method: "POST", body: user2Body, createdAt: Int(baseNow.timeIntervalSince1970) + 3)
        let capResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": user2Auth], body: user2Body), now: baseNow)
        #expect(capResp.statusCode == 503)
        let atomicDirect = store.registerAtomically(
            pubkeyHex: pub2,
            device: DeviceRegistration(token: "deadbeef090a0b0c", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseNow),
            now: baseNow
        )
        #expect(atomicDirect == .capacityExceeded)
        #expect(store.devices(forPubkeyHex: pub2, now: baseNow).isEmpty)

        // /v1/test-push rate limit (1/min) -> first 200, second 429
        let tp1 = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/test-push", method: "POST", createdAt: Int(baseNow.timeIntervalSince1970) + 4)
        let tp2 = try makeSignedNIP98Header(key: user1, url: "https://push.bitchat.free/v1/test-push", method: "POST", createdAt: Int(baseNow.timeIntervalSince1970) + 5)
        #expect((await router.handle(HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": tp1], body: Data()), now: baseNow)).statusCode == 200)
        #expect((await router.handle(HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": tp2], body: Data()), now: baseNow)).statusCode == 429)

        // Tombstone cap trims oldest entries
        _ = store.unregister(pubkeyHex: pub1, token: "deadbeef01020304", now: baseNow)
        _ = store.unregister(pubkeyHex: pub1, token: "deadbeef01020305", now: baseNow.addingTimeInterval(1))
        _ = store.unregister(pubkeyHex: pub1, token: "deadbeef01020306", now: baseNow.addingTimeInterval(2))
        #expect(store.snapshot(now: baseNow.addingTimeInterval(3)).tombstones.count == 2)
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

    @Test func relayWatcherRejectsOutOfRangeAndNonIntegerCreatedAtWithoutCrashing() async throws {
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
        let recipient = String(repeating: "c", count: 64)
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: true, silentOnly: false)
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)

        let maliciousCreatedAtLiterals = [
            "9223372036854775808",   // 2^63 — Double(Int.max) rounds up to this; must never trap
            "-9223372036854775809",  // below Int.min
            "1750000000.5",          // non-integer fractional timestamp
            "true"                   // JSON boolean bridging to NSNumber
        ]
        var eventIDs: [String] = []
        for (idx, literal) in maliciousCreatedAtLiterals.enumerated() {
            let id = String(repeating: String(format: "%x", idx + 1), count: 64)
            eventIDs.append(id)
            let frame = """
            ["EVENT","sub",{"id":"\(id)","pubkey":"\(String(repeating: "a", count: 64))","created_at":\(literal),"kind":1059,"tags":[["p","\(recipient)"]],"content":"cipher","sig":"\(String(repeating: "b", count: 128))"}]
            """
            watcher.handleRelayMessage(frame)
        }

        try await Task.sleep(for: .milliseconds(50))
        #expect(delivered.snapshot.isEmpty)
        for id in eventIDs {
            #expect(!store.hasSeenEvent(id))
        }
    }

    @Test func httpParserStatusTextAndRouterErrorPaths() async throws {
        // 1. parseHTTPRequest handles query strings, case-insensitive headers, bodies, and malformed inputs.
        #expect(PushGatewayRouter.parseHTTPRequest(Data("GET /health HTTP/1.1".utf8)) == nil)
        #expect(PushGatewayRouter.parseHTTPRequest(Data("BADLINE\r\n\r\n".utf8)) == nil)
        let rawPost = Data("POST /v1/register?foo=1 HTTP/1.1\r\nHost: push.example.com\r\nX-Custom:  abc \r\nContent-Type: application/json\r\n\r\n{\"a\":1}".utf8)
        let parsed = try #require(PushGatewayRouter.parseHTTPRequest(rawPost))
        #expect(parsed.method == "POST")
        #expect(parsed.path == "/v1/register")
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

        // 3. Router handles /health, 404 unknown route, 405 wrong method, 401 missing auth.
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
        #expect(throws: NIP98Error.self) {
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
        #expect(flyPeers.contains(flyCfg.selfPeer))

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
        #expect(store.registerAtomically(pubkeyHex: pub1, device: dev1, now: baseNow) == .registered(isNewPubkey: true, storedDevice: dev1))

        // Capacity-rejected registration AND snapshot merge must NOT delete pub2's tombstone.
        #expect(store.registerAtomically(pubkeyHex: pub2, device: dev2, now: baseNow.addingTimeInterval(5)) == .capacityExceeded)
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
        let regBody = try JSONSerialization.data(withJSONObject: ["token": "deadbeef01020304", "pubkey": userPub, "bundle_id": "chat.bitchat"])
        let regAuth = try makeSignedNIP98Header(key: user, url: "https://push.bitchat.free/v1/register", method: "POST", body: regBody, createdAt: Int(baseNow.timeIntervalSince1970))
        #expect((await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": regAuth], body: regBody), now: baseNow)).statusCode == 200)
        #expect(subRefreshCount.value == 1)

        let tpAuth = try makeSignedNIP98Header(key: user, url: "https://push.bitchat.free/v1/test-push", method: "POST", createdAt: Int(baseNow.timeIntervalSince1970) + 1)
        let tpResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/test-push", headers: ["authorization": tpAuth], body: Data()), now: baseNow)
        #expect(tpResp.statusCode == 502)
        #expect(routerStore.pubkeyCount == 0)
        #expect(subRefreshCount.value == 2)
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
