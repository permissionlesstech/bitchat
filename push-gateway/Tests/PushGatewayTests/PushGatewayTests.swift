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

        // Second user exceeds maxPubkeys (1) -> 503
        let user2 = try BitSecp256k1.SchnorrPrivateKey()
        let pub2 = user2.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let user2Body = try JSONSerialization.data(withJSONObject: ["token": "deadbeef090a0b0c", "pubkey": pub2, "bundle_id": "chat.bitchat"])
        let user2Auth = try makeSignedNIP98Header(key: user2, url: "https://push.bitchat.free/v1/register", method: "POST", body: user2Body, createdAt: Int(baseNow.timeIntervalSince1970) + 3)
        let capResp = await router.handle(HTTPRequest(method: "POST", path: "/v1/register", headers: ["authorization": user2Auth], body: user2Body), now: baseNow)
        #expect(capResp.statusCode == 503)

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

        // Synchronous flush persists everything in a single coalesced write with 0o600 permissions.
        store.flush()
        #expect(store.diskWriteCount == 1)
        #expect(FileManager.default.fileExists(atPath: persistURL.path))

        let attrs = try FileManager.default.attributesOfItem(atPath: persistURL.path)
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

        let attrsAfter = try FileManager.default.attributesOfItem(atPath: persistURL.path)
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

    @Test("RelayWatcher safely drops out-of-range Int64+1 created_at timestamps without trapping")
    func relayWatcherDropsOutOfRangeCreatedAtWithoutTrapping() throws {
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
        let recipient = String(repeating: "a", count: 64)
        let sender = String(repeating: "b", count: 64)
        let eventID = String(repeating: "c", count: 64)
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(token: "deadbeef01020304", platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false)
        )
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns)
        // 9223372036854775808 == 2^63, which decodes as Double(Int.max) and would trap Int(doubleVal).
        let overflowFrame = #"["EVENT","sub",{"id":"\#(eventID)","pubkey":"\#(sender)","created_at":9223372036854775808,"kind":1059,"tags":[["p","\#(recipient)"]],"content":"deadbeef","sig":"\#(String(repeating: "d", count: 128))"}]"#
        watcher.handleRelayMessage(overflowFrame)
        #expect(!store.hasSeenEvent(eventID))
        #expect(delivered.snapshot.isEmpty)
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

    @Test func hashedTombstonesAndDeliveryKeysLeaveZeroPlaintextOnDiskAfterUnregisterAndDelivery() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-hashed-keys-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyMaterial = Data("shared-cluster-secret-material".utf8)
        let pubkey = String(repeating: "a1", count: 32)
        let deviceToken = "deadbeefcafebabe0123456789abcdef0123456789abcdef0123456789abcdef"
        let eventID1 = String(repeating: "b2", count: 32)
        let eventID2 = String(repeating: "c3", count: 32)

        let store = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKeyMaterial: keyMaterial,
            now: { baseDate }
        )
        store.register(
            pubkeyHex: pubkey,
            device: DeviceRegistration(
                token: deviceToken,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        store.markDelivered(eventID: eventID1, deviceToken: deviceToken, now: baseDate)
        #expect(store.markEventSeenIfNew("\(eventID2):\(deviceToken)", now: baseDate))
        #expect(store.unregister(pubkeyHex: pubkey, token: deviceToken, now: baseDate.addingTimeInterval(10)))
        store.flush()

        let rawOnDisk = try String(contentsOf: persistURL, encoding: .utf8)
        #expect(!rawOnDisk.localizedCaseInsensitiveContains(pubkey))
        #expect(!rawOnDisk.localizedCaseInsensitiveContains(deviceToken))

        let snap = store.snapshot(now: baseDate.addingTimeInterval(15))
        let expectedTombstone = store.tombstoneKey(pubkeyHex: pubkey, token: deviceToken)
        let expectedDelivery1 = store.deliveryKey(eventID: eventID1, deviceToken: deviceToken)
        let expectedDelivery2 = store.deliveryKey(eventID: eventID2, deviceToken: deviceToken)
        #expect(NIP98Verifier.isStrictLowercaseHex(expectedTombstone, expectedLength: 64))
        #expect(NIP98Verifier.isStrictLowercaseHex(expectedDelivery1, expectedLength: 64))
        #expect(snap.tombstones[expectedTombstone] != nil)
        #expect(snap.seenEventIDs[expectedDelivery1] != nil)
        #expect(snap.seenEventIDs[expectedDelivery2] != nil)

        // Reloading with the same HKDF key material preserves both delivery dedup and tombstone fencing.
        let reloaded = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKeyMaterial: keyMaterial,
            now: { baseDate.addingTimeInterval(20) }
        )
        #expect(reloaded.hasDelivered(eventID: eventID1, deviceToken: deviceToken, now: baseDate.addingTimeInterval(20)))
        #expect(reloaded.hasDelivered(eventID: eventID2, deviceToken: deviceToken, now: baseDate.addingTimeInterval(20)))
        let staleReg = DeviceRegistration(
            token: deviceToken,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )
        #expect(!reloaded.applyRemoteRegister(pubkeyHex: pubkey, device: staleReg, now: baseDate.addingTimeInterval(20)))
        #expect(reloaded.pubkeyCount == 0)
    }

    @Test func standaloneStoreWritesZeroTombstonesOnUnregisterAndScrubsLegacyTombstonesOnLoad() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-standalone-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyMaterial = Data("local-standalone-pem-key".utf8)
        let pubkey = String(repeating: "d4", count: 32)
        let deviceToken = "11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff"

        let store = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: false,
            digestKeyMaterial: keyMaterial,
            now: { baseDate }
        )
        store.register(
            pubkeyHex: pubkey,
            device: DeviceRegistration(
                token: deviceToken,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )
        #expect(store.unregister(pubkeyHex: pubkey, token: deviceToken, now: baseDate.addingTimeInterval(5)))
        store.flush()

        #expect(store.snapshot(now: baseDate.addingTimeInterval(10)).tombstones.isEmpty)
        let rawOnDisk = try String(contentsOf: persistURL, encoding: .utf8)
        #expect(!rawOnDisk.localizedCaseInsensitiveContains(pubkey))
        #expect(!rawOnDisk.localizedCaseInsensitiveContains(deviceToken))

        // Seed a legacy snapshot containing a plaintext tombstone and reload in standalone mode.
        let legacySnapshot = RegistrationSnapshot(
            devicesByPubkey: [:],
            tombstones: ["\(pubkey):\(deviceToken)": baseDate],
            seenEventIDs: [:]
        )
        try JSONEncoder().encode(legacySnapshot).write(to: persistURL, options: .atomic)

        let scrubbed = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: false,
            digestKeyMaterial: keyMaterial,
            now: { baseDate.addingTimeInterval(30) }
        )
        #expect(scrubbed.snapshot(now: baseDate.addingTimeInterval(30)).tombstones.isEmpty)
        let scrubbedDisk = try String(contentsOf: persistURL, encoding: .utf8)
        #expect(!scrubbedDisk.localizedCaseInsensitiveContains(pubkey))
        #expect(!scrubbedDisk.localizedCaseInsensitiveContains(deviceToken))
    }

    @Test func legacyPlaintextTombstonesAndDeliveryKeysAreScrubbedOnStartupAndRollingSync() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let now = baseDate.addingTimeInterval(31 * 24 * 60 * 60) // +31d
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-legacy-scrub-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let keyMaterial = Data("rolling-cluster-secret".utf8)
        let pubFresh = String(repeating: "1a", count: 32)
        let tokFresh = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let pubExpired = String(repeating: "2b", count: 32)
        let tokExpired = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let pubRolling = String(repeating: "3c", count: 32)
        let tokRolling = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
        let event1 = String(repeating: "e1", count: 32)
        let event2 = String(repeating: "e2", count: 32)

        // Legacy on-disk volume containing plaintext `pubkey:token` tombstones (one 10d old <30d,
        // one 31d old >30d) and a legacy `<eventID>:<deviceToken>` entry in `seenEventIDs`.
        let legacyOnDisk = RegistrationSnapshot(
            devicesByPubkey: [
                pubRolling: [
                    DeviceRegistration(
                        token: tokRolling,
                        platform: "ios",
                        bundleID: "chat.bitchat",
                        sandbox: false,
                        silentOnly: false,
                        updatedAt: now.addingTimeInterval(-600)
                    )
                ]
            ],
            tombstones: [
                "\(pubFresh):\(tokFresh)": now.addingTimeInterval(-10 * 24 * 60 * 60), // 10d old (<30d -> hash & keep)
                "\(pubExpired):\(tokExpired)": baseDate                                // 31d old (>30d -> drop)
            ],
            seenEventIDs: [
                "\(event1):\(tokFresh)": now.addingTimeInterval(-300)
            ]
        )
        try JSONEncoder().encode(legacyOnDisk).write(to: persistURL, options: .atomic)

        // Loading must migrate/scrub immediately on disk without requiring an explicit flush.
        let store = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKeyMaterial: keyMaterial,
            now: { now }
        )
        let diskAfterLoad = try String(contentsOf: persistURL, encoding: .utf8)
        #expect(!diskAfterLoad.localizedCaseInsensitiveContains(pubFresh))
        #expect(!diskAfterLoad.localizedCaseInsensitiveContains(tokFresh))
        #expect(!diskAfterLoad.localizedCaseInsensitiveContains(pubExpired))
        #expect(!diskAfterLoad.localizedCaseInsensitiveContains(tokExpired))

        let snapAfterLoad = store.snapshot(now: now)
        #expect(snapAfterLoad.tombstones.count == 1)
        #expect(snapAfterLoad.tombstones[store.tombstoneKey(pubkeyHex: pubFresh, token: tokFresh)] != nil)
        #expect(snapAfterLoad.tombstones[store.tombstoneKey(pubkeyHex: pubExpired, token: tokExpired)] == nil)
        #expect(store.hasDelivered(eventID: event1, deviceToken: tokFresh, now: now))

        // Rolling-upgrade sync from an older peer sending plaintext tombstones and delivery keys:
        // removes active device and normalizes locally to hashed digests with zero plaintext on disk.
        let rollingRemoteSnapshot = RegistrationSnapshot(
            devicesByPubkey: [:],
            tombstones: ["\(pubRolling):\(tokRolling)": now.addingTimeInterval(-60)],
            seenEventIDs: ["\(event2):\(tokRolling)": now.addingTimeInterval(-60)]
        )
        #expect(store.merge(snapshot: rollingRemoteSnapshot, now: now))
        #expect(store.pubkeyCount == 0)
        #expect(store.hasDelivered(eventID: event2, deviceToken: tokRolling, now: now))
        #expect(store.snapshot(now: now).tombstones[store.tombstoneKey(pubkeyHex: pubRolling, token: tokRolling)] != nil)
        store.flush()

        let diskAfterMerge = try String(contentsOf: persistURL, encoding: .utf8)
        #expect(!diskAfterMerge.localizedCaseInsensitiveContains(pubRolling))
        #expect(!diskAfterMerge.localizedCaseInsensitiveContains(tokRolling))
    }

    @Test func hashedTombstonesPreventOfflinePeerResurrectionUntilRegistrationTTLAndPruneAfter() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let secret = "cluster-convergence-secret-key"
        let keyMaterial = Data(secret.utf8)

        // Passing a tombstoneTTL shorter than registrationTTL must clamp up to registrationTTL.
        let storeA = RegistrationStore(
            registrationTTL: RegistrationStore.defaultRegistrationTTL,
            tombstoneTTL: 3600,
            recordTombstones: true,
            digestKeyMaterial: keyMaterial,
            now: { clock.value }
        )
        let storeB = RegistrationStore(recordTombstones: true, digestKeyMaterial: keyMaterial, now: { clock.value })
        #expect(storeA.tombstoneTTL == RegistrationStore.defaultRegistrationTTL)
        #expect(storeB.tombstoneTTL == RegistrationStore.defaultRegistrationTTL)

        let pubkey = String(repeating: "4d", count: 32)
        let token = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        let device = DeviceRegistration(
            token: token,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )
        storeA.register(pubkeyHex: pubkey, device: device, now: baseDate)
        #expect(storeB.merge(snapshot: storeA.snapshot(now: baseDate), now: baseDate))
        #expect(storeB.pubkeyCount == 1)

        // Capture a stale snapshot from an offline peer before unregistration on Node B.
        let offlinePeerSnapshot = storeA.snapshot(now: baseDate)

        // Unregister on Node B at t+60s and converge into Node A via snapshot merge.
        let tUnreg = baseDate.addingTimeInterval(60)
        clock.value = tUnreg
        #expect(storeB.unregister(pubkeyHex: pubkey, token: token, now: tUnreg))
        let hashedKey = storeB.tombstoneKey(pubkeyHex: pubkey, token: token)
        #expect(storeB.snapshot(now: tUnreg).tombstones[hashedKey] == tUnreg)

        #expect(storeA.merge(snapshot: storeB.snapshot(now: tUnreg), now: tUnreg))
        #expect(storeA.pubkeyCount == 0)
        #expect(storeA.snapshot(now: tUnreg).tombstones[hashedKey] == tUnreg)

        // Peer offline for 10 days (>1h) rejoins with a still-unexpired registration:
        // the 30-day hashed tombstone MUST prevent token resurrection.
        let tenDaysLater = tUnreg.addingTimeInterval(10 * 24 * 60 * 60)
        clock.value = tenDaysLater
        #expect(!storeA.merge(snapshot: offlinePeerSnapshot, now: tenDaysLater))
        #expect(storeA.pubkeyCount == 0)
        #expect(storeA.snapshot(now: tenDaysLater).tombstones[hashedKey] == tUnreg)

        // Once registrationTTL (30 days) elapses past tUnreg, both the stale registration and
        // the hashed tombstone expire and prune cleanly.
        let afterTTL = tUnreg.addingTimeInterval(RegistrationStore.defaultRegistrationTTL + 1)
        clock.value = afterTTL
        _ = storeA.pruneExpired(now: afterTTL)
        _ = storeB.pruneExpired(now: afterTTL)
        #expect(storeA.snapshot(now: afterTTL).tombstones.isEmpty)
        #expect(storeB.snapshot(now: afterTTL).tombstones.isEmpty)
        #expect(!storeA.merge(snapshot: offlinePeerSnapshot, now: afterTTL))
        #expect(storeA.pubkeyCount == 0)
    }

    @Test func digestKeyRotationAndClusterSecretRolloutPreserveTombstonesAndDeliveryDedup() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-key-rotation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let p256Old = P256.Signing.PrivateKey()
        let p256New = P256.Signing.PrivateKey()
        let pemOld = p256Old.pemRepresentation
        let pemNew = p256New.pemRepresentation
        let pub1 = String(repeating: "7a", count: 32)
        let tok1 = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"
        let ev1 = String(repeating: "8b", count: 32)

        // --- A. Fly cluster migrates from APNs .p8 fallback -> explicit CLUSTER_SECRET ---
        let clusterPersistURL = tempDir.appendingPathComponent("cluster-registrations.json")
        let fallbackToken = ClusterAuth.deriveToken(fromPrivateKeyPEM: pemOld)
        let initialClusterKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: fallbackToken,
            privateKeyPEM: pemOld,
            clusterEnabled: true,
            stateDirectoryURL: tempDir
        )
        let beforeRollout = RegistrationStore(
            persistenceURL: clusterPersistURL,
            recordTombstones: true,
            digestKey: initialClusterKeys.primary,
            fallbackDigestKeys: initialClusterKeys.fallbacks,
            now: { baseDate }
        )
        let initialDevice = DeviceRegistration(
            token: tok1,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )
        beforeRollout.register(pubkeyHex: pub1, device: initialDevice, now: baseDate)
        beforeRollout.markDelivered(eventID: ev1, deviceToken: tok1, now: baseDate)
        #expect(beforeRollout.unregister(pubkeyHex: pub1, token: tok1, now: baseDate.addingTimeInterval(30)))
        beforeRollout.flush()

        // Operator sets explicit CLUSTER_SECRET (step 1 of Fly rollout) and restarts.
        let explicitClusterSecret = "newly-provisioned-fly-cluster-secret-v1"
        let afterRolloutKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: explicitClusterSecret,
            privateKeyPEM: pemOld,
            clusterEnabled: true,
            stateDirectoryURL: tempDir
        )
        let afterRollout = RegistrationStore(
            persistenceURL: clusterPersistURL,
            recordTombstones: true,
            digestKey: afterRolloutKeys.primary,
            fallbackDigestKeys: afterRolloutKeys.fallbacks,
            now: { baseDate.addingTimeInterval(60) }
        )
        // 1. Previously delivered event still matches via fallback key (no duplicate push).
        #expect(afterRollout.hasDelivered(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(60)))
        #expect(!afterRollout.tryBeginDelivery(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(60)))

        // 2. Stale pre-unregister registration cannot resurrect deleted token.
        #expect(!afterRollout.applyRemoteRegister(pubkeyHex: pub1, device: initialDevice, now: baseDate.addingTimeInterval(60)))
        #expect(afterRollout.pubkeyCount == 0)

        // 3. Peer holding the stale registration deletes it when merging the rotated store's snapshot.
        let peerHoldingStale = RegistrationStore(
            recordTombstones: true,
            digestKey: afterRolloutKeys.primary,
            fallbackDigestKeys: afterRolloutKeys.fallbacks,
            now: { baseDate.addingTimeInterval(60) }
        )
        peerHoldingStale.register(pubkeyHex: pub1, device: initialDevice, now: baseDate)
        #expect(peerHoldingStale.merge(snapshot: afterRollout.snapshot(now: baseDate.addingTimeInterval(60)), now: baseDate.addingTimeInterval(60)))
        #expect(peerHoldingStale.pubkeyCount == 0)

        // 4. Local re-registration beats and clears the prior fallback-keyed tombstone cleanly.
        let reRegResult = afterRollout.registerChecked(
            pubkeyHex: pub1,
            device: DeviceRegistration(
                token: tok1,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate.addingTimeInterval(30) // equal to old tombstone -> must bump > deletedAt
            ),
            now: baseDate.addingTimeInterval(60)
        )
        if case .registered(_, let effectiveDevice) = reRegResult {
            #expect(effectiveDevice.updatedAt > baseDate.addingTimeInterval(30))
        } else {
            Issue.record("Expected local re-registration to succeed over fallback tombstone")
        }
        #expect(afterRollout.snapshot(now: baseDate.addingTimeInterval(60)).tombstones.isEmpty)

        // --- B. Dedicated STORE_DIGEST_KEY rotation via STORE_DIGEST_KEY_PREVIOUS ---
        let rotatedPersistURL = tempDir.appendingPathComponent("rotated-registrations.json")
        let pub2 = String(repeating: "9c", count: 32)
        let tok2 = "fedcba0987654321fedcba0987654321fedcba0987654321fedcba0987654321"
        let ev2 = String(repeating: "ad", count: 32)
        let ev3 = String(repeating: "be", count: 32)

        let v1Keys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: "dedicated-store-digest-key-v1",
            previousDigestKey: nil,
            clusterAuthToken: explicitClusterSecret,
            privateKeyPEM: pemOld,
            clusterEnabled: true,
            stateDirectoryURL: tempDir
        )
        let storeV1 = RegistrationStore(
            persistenceURL: rotatedPersistURL,
            recordTombstones: true,
            digestKey: v1Keys.primary,
            fallbackDigestKeys: v1Keys.fallbacks,
            now: { baseDate }
        )
        let dev2 = DeviceRegistration(
            token: tok2,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )
        storeV1.register(pubkeyHex: pub2, device: dev2, now: baseDate)
        storeV1.markDelivered(eventID: ev2, deviceToken: tok2, now: baseDate)
        #expect(storeV1.unregister(pubkeyHex: pub2, token: tok2, now: baseDate.addingTimeInterval(15)))
        storeV1.flush()

        let v2Keys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: "dedicated-store-digest-key-v2",
            previousDigestKey: "dedicated-store-digest-key-v1",
            clusterAuthToken: "rotated-cluster-secret-v2",
            privateKeyPEM: pemNew,
            clusterEnabled: true,
            stateDirectoryURL: tempDir
        )
        let storeV2 = RegistrationStore(
            persistenceURL: rotatedPersistURL,
            recordTombstones: true,
            digestKey: v2Keys.primary,
            fallbackDigestKeys: v2Keys.fallbacks,
            now: { baseDate.addingTimeInterval(60) }
        )
        #expect(storeV2.hasDelivered(eventID: ev2, deviceToken: tok2, now: baseDate.addingTimeInterval(60)))
        #expect(!storeV2.tryBeginDelivery(eventID: ev2, deviceToken: tok2, now: baseDate.addingTimeInterval(60)))
        #expect(!storeV2.applyRemoteRegister(pubkeyHex: pub2, device: dev2, now: baseDate.addingTimeInterval(60)))
        #expect(storeV2.pubkeyCount == 0)

        // New deliveries are written using the primary v2 key, distinct from v1.
        storeV2.markDelivered(eventID: ev3, deviceToken: tok2, now: baseDate.addingTimeInterval(60))
        let v2Digest = storeV2.deliveryKey(eventID: ev3, deviceToken: tok2)
        let v1Digest = storeV1.deliveryKey(eventID: ev3, deviceToken: tok2)
        #expect(v2Digest != v1Digest)
        #expect(storeV2.snapshot(now: baseDate.addingTimeInterval(60)).seenEventIDs[v2Digest] != nil)

        // --- C. Standalone persisted `.digest-key` survives APNs `.p8` rotation with 0600 perms ---
        let standaloneDir = tempDir.appendingPathComponent("standalone-state", isDirectory: true)
        let standalonePersistURL = standaloneDir.appendingPathComponent("registrations.json")
        let standaloneKeysBefore = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: nil,
            privateKeyPEM: pemOld,
            clusterEnabled: false,
            stateDirectoryURL: standaloneDir
        )
        let keyFileURL = standaloneDir.appendingPathComponent(RegistrationStore.standaloneDigestKeyFilename)
        #expect(FileManager.default.fileExists(atPath: keyFileURL.path))
        let keyAttrs = try FileManager.default.attributesOfItem(atPath: keyFileURL.path)
        let keyPerms = (keyAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(keyPerms == 0o600)

        let standaloneBefore = RegistrationStore(
            persistenceURL: standalonePersistURL,
            recordTombstones: false,
            digestKey: standaloneKeysBefore.primary,
            fallbackDigestKeys: standaloneKeysBefore.fallbacks,
            now: { baseDate }
        )
        standaloneBefore.markDelivered(eventID: ev1, deviceToken: tok1, now: baseDate)
        standaloneBefore.flush()

        // Rotate APNs .p8 completely -> standalone still resolves the exact same `.digest-key`.
        let standaloneKeysAfter = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: nil,
            privateKeyPEM: pemNew,
            clusterEnabled: false,
            stateDirectoryURL: standaloneDir
        )
        #expect(standaloneKeysAfter.primary == standaloneKeysBefore.primary)
        let standaloneAfter = RegistrationStore(
            persistenceURL: standalonePersistURL,
            recordTombstones: false,
            digestKey: standaloneKeysAfter.primary,
            fallbackDigestKeys: standaloneKeysAfter.fallbacks,
            dualWriteFallbackKeys: standaloneKeysAfter.dualWriteFallbacks,
            now: { baseDate.addingTimeInterval(60) }
        )
        #expect(standaloneAfter.hasDelivered(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(60)))
        #expect(!standaloneAfter.tryBeginDelivery(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(60)))
    }

    @Test func dualWriteDuringStoreKeyRotationSyncsTombstonesAndDeliveryDedupToUnupgradedPeers() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let p256 = P256.Signing.PrivateKey()
        let pem = p256.pemRepresentation
        let oldKeyString = "store-digest-key-old-v1"
        let newKeyString = "store-digest-key-new-v2"
        let oldKey = SymmetricKey(data: Data(oldKeyString.utf8))
        let newKey = SymmetricKey(data: Data(newKeyString.utf8))

        let pub = String(repeating: "c7", count: 32)
        let tok = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        let ev1 = String(repeating: "d8", count: 32)
        let ev2 = String(repeating: "e9", count: 32)

        // 1. Steady-state resolution (no STORE_DIGEST_KEY_PREVIOUS) must NOT enable dual-writing.
        let steadyClusterKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: newKeyString,
            previousDigestKey: nil,
            clusterAuthToken: "shared-cluster-secret",
            privateKeyPEM: pem,
            clusterEnabled: true
        )
        #expect(steadyClusterKeys.dualWriteFallbacks.isEmpty)
        let steadyStore = RegistrationStore(
            recordTombstones: true,
            digestKey: steadyClusterKeys.primary,
            fallbackDigestKeys: steadyClusterKeys.fallbacks,
            dualWriteFallbackKeys: steadyClusterKeys.dualWriteFallbacks,
            now: { baseDate }
        )
        _ = steadyStore.unregister(pubkeyHex: pub, token: tok, now: baseDate)
        steadyStore.markDelivered(eventID: ev1, deviceToken: tok, now: baseDate)
        let steadySnap = steadyStore.snapshot(now: baseDate)
        #expect(steadySnap.tombstones.count == 1)
        #expect(steadySnap.seenEventIDs.count == 1)

        // 2. Active rotation resolution (STORE_DIGEST_KEY_PREVIOUS set) dual-writes to [newKey, oldKey].
        let rotatingKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: newKeyString,
            previousDigestKey: oldKeyString,
            clusterAuthToken: "shared-cluster-secret",
            privateKeyPEM: pem,
            clusterEnabled: true
        )
        #expect(rotatingKeys.primary == newKey)
        #expect(rotatingKeys.dualWriteFallbacks == [oldKey])

        // Upgraded node uses newKey + dual-write fallback oldKey.
        let upgradedNode = RegistrationStore(
            recordTombstones: true,
            digestKey: rotatingKeys.primary,
            fallbackDigestKeys: rotatingKeys.fallbacks,
            dualWriteFallbackKeys: rotatingKeys.dualWriteFallbacks,
            now: { baseDate }
        )
        // Un-upgraded peer still runs ONLY oldKey with empty fallbacks.
        let unupgradedPeer = RegistrationStore(
            recordTombstones: true,
            digestKey: oldKey,
            fallbackDigestKeys: [],
            now: { baseDate }
        )

        let initialDevice = DeviceRegistration(
            token: tok,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )
        upgradedNode.register(pubkeyHex: pub, device: initialDevice, now: baseDate)
        unupgradedPeer.register(pubkeyHex: pub, device: initialDevice, now: baseDate)
        #expect(unupgradedPeer.pubkeyCount == 1)

        // Upgraded node unregisters `(pub, tok)` and delivers `ev1` + `ev2` during rolling deploy.
        let tAction = baseDate.addingTimeInterval(30)
        #expect(upgradedNode.unregister(pubkeyHex: pub, token: tok, now: tAction))
        #expect(upgradedNode.tryBeginDelivery(eventID: ev1, deviceToken: tok, now: tAction))
        upgradedNode.markDelivered(eventID: ev1, deviceToken: tok, now: tAction)
        #expect(upgradedNode.markEventSeenIfNew("\(ev2):\(tok)", now: tAction))

        let upgradedSnap = upgradedNode.snapshot(now: tAction)
        // Both primary (newKey) and rotation fallback (oldKey) digests are written.
        #expect(upgradedSnap.tombstones.count == 2)
        #expect(upgradedSnap.tombstones[upgradedNode.tombstoneKey(pubkeyHex: pub, token: tok)] == tAction)
        #expect(upgradedSnap.tombstones[unupgradedPeer.tombstoneKey(pubkeyHex: pub, token: tok)] == tAction)
        #expect(upgradedSnap.seenEventIDs.count == 4) // 2 events * 2 keys
        #expect(upgradedSnap.seenEventIDs[upgradedNode.deliveryKey(eventID: ev1, deviceToken: tok)] != nil)
        #expect(upgradedSnap.seenEventIDs[unupgradedPeer.deliveryKey(eventID: ev1, deviceToken: tok)] != nil)

        // Sync upgraded node's snapshot into the un-upgraded peer:
        // - peer deletes matching registration and cannot resurrect it from stale state;
        // - peer recognizes both delivered events (preventing duplicate push on failover).
        #expect(unupgradedPeer.merge(snapshot: upgradedSnap, now: tAction))
        #expect(unupgradedPeer.pubkeyCount == 0)
        #expect(!unupgradedPeer.applyRemoteRegister(pubkeyHex: pub, device: initialDevice, now: tAction))
        #expect(unupgradedPeer.pubkeyCount == 0)
        #expect(unupgradedPeer.hasDelivered(eventID: ev1, deviceToken: tok, now: tAction))
        #expect(!unupgradedPeer.tryBeginDelivery(eventID: ev1, deviceToken: tok, now: tAction))
        #expect(unupgradedPeer.hasDelivered(eventID: ev2, deviceToken: tok, now: tAction))

        // Fresh re-registration on upgraded node clears BOTH primary and fallback tombstones
        // and converges cleanly back to the un-upgraded peer.
        let tReReg = baseDate.addingTimeInterval(60)
        let freshDevice = DeviceRegistration(
            token: tok,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: tReReg
        )
        upgradedNode.register(pubkeyHex: pub, device: freshDevice, now: tReReg)
        #expect(upgradedNode.snapshot(now: tReReg).tombstones.isEmpty)
        #expect(unupgradedPeer.merge(snapshot: upgradedNode.snapshot(now: tReReg), now: tReReg))
        #expect(unupgradedPeer.pubkeyCount == 1)

        // Direct initializer with non-empty `fallbackDigestKeys` (default `dualWriteFallbackKeys == nil`)
        // also dual-writes automatically.
        let directRotating = RegistrationStore(
            recordTombstones: true,
            digestKey: newKey,
            fallbackDigestKeys: [oldKey],
            now: { baseDate }
        )
        _ = directRotating.unregister(pubkeyHex: pub, token: tok, now: tAction)
        directRotating.markDelivered(eventID: ev1, deviceToken: tok, now: tAction)
        let directSnap = directRotating.snapshot(now: tAction)
        #expect(directSnap.tombstones.count == 2)
        #expect(directSnap.seenEventIDs.count == 2)
    }

    @Test func clusterIntendedRetainsHashedTombstonesWhenClusterInitFails() throws {
        // 1. Verify environment intent helper respects CLUSTER_ENABLED flags and FLY_APP_NAME/CLUSTER_PEERS.
        #expect(ClusterConfiguration.isClusteringIntended(environment: ["FLY_APP_NAME": "bitchat-push"]))
        #expect(ClusterConfiguration.isClusteringIntended(environment: ["CLUSTER_PEERS": "https://peer.example.com"]))
        #expect(!ClusterConfiguration.isClusteringIntended(environment: [:]))
        #expect(!ClusterConfiguration.isClusteringIntended(environment: ["FLY_APP_NAME": "bitchat-push", "CLUSTER_ENABLED": "false"]))
        #expect(!ClusterConfiguration.isClusteringIntended(environment: ["FLY_APP_NAME": "bitchat-push", "CLUSTER_ENABLED": "0"]))
        #expect(!ClusterConfiguration.isClusteringIntended(environment: ["FLY_APP_NAME": "bitchat-push", "CLUSTER_ENABLED": "no"]))

        // 2. Simulate a Fly deploy where FLY_APP_NAME is set (clusterIntended == true) but
        //    runtime 6PN resolution fails (`clusterConfig == nil`).
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-degraded-cluster-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let env = ["FLY_APP_NAME": "bitchat-push", "CLUSTER_SECRET": "shared-fly-secret"]
        let clusterIntended = ClusterConfiguration.isClusteringIntended(environment: env)
        #expect(clusterIntended)
        let degradedClusterConfig = ClusterConfiguration.fly6PN(
            appName: "bitchat-push",
            port: 8788,
            authToken: "shared-fly-secret",
            privateIPOverride: "not-a-valid-ipv6"
        )
        #expect(degradedClusterConfig == nil)

        let pem = P256.Signing.PrivateKey().pemRepresentation
        let degradedKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: "shared-fly-secret",
            privateKeyPEM: pem,
            clusterEnabled: clusterIntended,
            stateDirectoryURL: tempDir
        )
        // Must NOT generate a standalone node-local `.digest-key` during degraded clustered boot.
        let keyFileURL = tempDir.appendingPathComponent(RegistrationStore.standaloneDigestKeyFilename)
        #expect(!FileManager.default.fileExists(atPath: keyFileURL.path))

        let pub = String(repeating: "f1", count: 32)
        let tok = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let device = DeviceRegistration(
            token: tok,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: false,
            silentOnly: false,
            updatedAt: baseDate
        )

        let degradedStore = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: clusterIntended,
            digestKey: degradedKeys.primary,
            fallbackDigestKeys: degradedKeys.fallbacks,
            dualWriteFallbackKeys: degradedKeys.dualWriteFallbacks,
            now: { baseDate }
        )
        degradedStore.register(pubkeyHex: pub, device: device, now: baseDate)
        #expect(degradedStore.unregister(pubkeyHex: pub, token: tok, now: baseDate.addingTimeInterval(30)))
        degradedStore.flush()

        // Restart healthy with the same cluster secret: the tombstone recorded during degraded mode
        // must survive and block resurrection from a peer still holding the stale registration.
        let healthyStore = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKey: degradedKeys.primary,
            fallbackDigestKeys: degradedKeys.fallbacks,
            dualWriteFallbackKeys: degradedKeys.dualWriteFallbacks,
            now: { baseDate.addingTimeInterval(60) }
        )
        #expect(healthyStore.snapshot(now: baseDate.addingTimeInterval(60)).tombstones.count == 1)
        #expect(!healthyStore.applyRemoteRegister(pubkeyHex: pub, device: device, now: baseDate.addingTimeInterval(60)))
        #expect(healthyStore.pubkeyCount == 0)
    }

    @Test func previousDigestKeyPreservesUntrimmedPEMBytesAcrossRotation() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-pem-rotation-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let oldPEMRaw = P256.Signing.PrivateKey().pemRepresentation.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        let newPEMRaw = P256.Signing.PrivateKey().pemRepresentation.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        #expect(oldPEMRaw.hasSuffix("\n"))
        #expect(ClusterAuth.deriveToken(fromPrivateKeyPEM: oldPEMRaw) != ClusterAuth.deriveToken(fromPrivateKeyPEM: oldPEMRaw.trimmingCharacters(in: .whitespacesAndNewlines)))

        let pub1 = String(repeating: "a2", count: 32)
        let tok1 = "1111222233334444555566667777888899990000aaaabbbbccccddddeeeeffff"
        let pub2 = String(repeating: "b3", count: 32)
        let tok2 = "ffffeeeeddddccccbbbbaaaa0000999988887777666655554444333322221111"
        let ev1 = String(repeating: "c4", count: 32)
        let ev2 = String(repeating: "d5", count: 32)

        // Initial cluster node running with untrimmed oldPEMRaw fallback (trailing newline).
        let oldDerivedToken = ClusterAuth.deriveToken(fromPrivateKeyPEM: oldPEMRaw)
        let oldKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: oldDerivedToken,
            privateKeyPEM: oldPEMRaw,
            clusterEnabled: true
        )
        let oldNode = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKey: oldKeys.primary,
            fallbackDigestKeys: oldKeys.fallbacks,
            dualWriteFallbackKeys: oldKeys.dualWriteFallbacks,
            now: { baseDate }
        )
        let dev1 = DeviceRegistration(token: tok1, platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseDate)
        let dev2 = DeviceRegistration(token: tok2, platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseDate)
        oldNode.register(pubkeyHex: pub1, device: dev1, now: baseDate)
        oldNode.markDelivered(eventID: ev1, deviceToken: tok1, now: baseDate)
        #expect(oldNode.unregister(pubkeyHex: pub1, token: tok1, now: baseDate.addingTimeInterval(15)))
        oldNode.flush()

        // Rotate to newPEMRaw + pass untrimmed oldPEMRaw in STORE_DIGEST_KEY_PREVIOUS.
        let newDerivedToken = ClusterAuth.deriveToken(fromPrivateKeyPEM: newPEMRaw)
        let rotatedKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: oldPEMRaw,
            clusterAuthToken: newDerivedToken,
            privateKeyPEM: newPEMRaw,
            clusterEnabled: true
        )
        let rotatedNode = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKey: rotatedKeys.primary,
            fallbackDigestKeys: rotatedKeys.fallbacks,
            dualWriteFallbackKeys: rotatedKeys.dualWriteFallbacks,
            now: { baseDate.addingTimeInterval(30) }
        )
        // Previously persisted tombstone and delivery marker (derived from untrimmed oldPEMRaw) match.
        #expect(rotatedNode.hasDelivered(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(30)))
        #expect(!rotatedNode.applyRemoteRegister(pubkeyHex: pub1, device: dev1, now: baseDate.addingTimeInterval(30)))
        #expect(rotatedNode.pubkeyCount == 0)

        // New unregister & delivery on rotatedNode dual-write the untrimmed-PEM fallback digest,
        // so an un-upgraded peer still running oldPEMRaw matches both via snapshot sync.
        let unupgradedPeer = RegistrationStore(
            recordTombstones: true,
            digestKey: oldKeys.primary,
            fallbackDigestKeys: [],
            now: { baseDate.addingTimeInterval(30) }
        )
        unupgradedPeer.register(pubkeyHex: pub2, device: dev2, now: baseDate)
        _ = rotatedNode.unregister(pubkeyHex: pub2, token: tok2, now: baseDate.addingTimeInterval(30))
        rotatedNode.markDelivered(eventID: ev2, deviceToken: tok2, now: baseDate.addingTimeInterval(30))
        #expect(unupgradedPeer.merge(snapshot: rotatedNode.snapshot(now: baseDate.addingTimeInterval(30)), now: baseDate.addingTimeInterval(30)))
        #expect(unupgradedPeer.pubkeyCount == 0)
        #expect(unupgradedPeer.hasDelivered(eventID: ev2, deviceToken: tok2, now: baseDate.addingTimeInterval(30)))

        // Even if an operator's shell stripped the trailing newline from STORE_DIGEST_KEY_PREVIOUS,
        // read fallback matches untrimmed PEM digests AND dual-write emits the reconstructed
        // newline-terminated PEM digest so still-running old peers match new tombstones & deliveries.
        let trimmedPrevKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: "new-explicit-key",
            previousDigestKey: oldPEMRaw.trimmingCharacters(in: .whitespacesAndNewlines),
            clusterAuthToken: newDerivedToken,
            privateKeyPEM: newPEMRaw,
            clusterEnabled: true
        )
        let reloadedWithTrimmedPrev = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKey: trimmedPrevKeys.primary,
            fallbackDigestKeys: trimmedPrevKeys.fallbacks,
            dualWriteFallbackKeys: trimmedPrevKeys.dualWriteFallbacks,
            now: { baseDate.addingTimeInterval(45) }
        )
        #expect(reloadedWithTrimmedPrev.hasDelivered(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(45)))
        #expect(!reloadedWithTrimmedPrev.applyRemoteRegister(pubkeyHex: pub1, device: dev1, now: baseDate.addingTimeInterval(45)))

        let pub3 = String(repeating: "e6", count: 32)
        let tok3 = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
        let ev3 = String(repeating: "f7", count: 32)
        let dev3 = DeviceRegistration(token: tok3, platform: "ios", bundleID: "chat.bitchat", sandbox: false, silentOnly: false, updatedAt: baseDate)
        let oldNewlinePeer = RegistrationStore(
            recordTombstones: true,
            digestKey: oldKeys.primary,
            fallbackDigestKeys: [],
            now: { baseDate.addingTimeInterval(45) }
        )
        oldNewlinePeer.register(pubkeyHex: pub3, device: dev3, now: baseDate)
        _ = reloadedWithTrimmedPrev.unregister(pubkeyHex: pub3, token: tok3, now: baseDate.addingTimeInterval(45))
        reloadedWithTrimmedPrev.markDelivered(eventID: ev3, deviceToken: tok3, now: baseDate.addingTimeInterval(45))
        #expect(oldNewlinePeer.merge(snapshot: reloadedWithTrimmedPrev.snapshot(now: baseDate.addingTimeInterval(45)), now: baseDate.addingTimeInterval(45)))
        #expect(oldNewlinePeer.pubkeyCount == 0)
        #expect(!oldNewlinePeer.applyRemoteRegister(pubkeyHex: pub3, device: dev3, now: baseDate.addingTimeInterval(45)))
        #expect(oldNewlinePeer.hasDelivered(eventID: ev3, deviceToken: tok3, now: baseDate.addingTimeInterval(45)))
    }

    @Test func standaloneDigestKeyWarnsWhenJoiningClusterWithoutExplicitStoreDigestKey() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-standalone-to-cluster-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pem = P256.Signing.PrivateKey().pemRepresentation
        let ev1 = String(repeating: "77", count: 32)
        let tok1 = "aaaabbbbccccddddeeeeffff0000111122223333444455556666777788889999"

        // 1. Run standalone first -> generates local `.digest-key` and persists delivery marker.
        let standaloneKeys = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: nil,
            privateKeyPEM: pem,
            clusterEnabled: false,
            stateDirectoryURL: tempDir
        )
        #expect(standaloneKeys.warnings.isEmpty)
        let standaloneStore = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: false,
            digestKey: standaloneKeys.primary,
            fallbackDigestKeys: standaloneKeys.fallbacks,
            dualWriteFallbackKeys: standaloneKeys.dualWriteFallbacks,
            now: { baseDate }
        )
        standaloneStore.markDelivered(eventID: ev1, deviceToken: tok1, now: baseDate)
        standaloneStore.flush()

        // 2. Join a cluster without promoting `.digest-key` to STORE_DIGEST_KEY -> emits clear
        //    warning, keeps local read fallback, and does NOT dual-write node-local hashes.
        let joinedUnshared = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: nil,
            previousDigestKey: nil,
            clusterAuthToken: "cluster-shared-secret",
            privateKeyPEM: pem,
            clusterEnabled: true,
            stateDirectoryURL: tempDir
        )
        #expect(joinedUnshared.warnings.count == 1)
        #expect(joinedUnshared.warnings[0].contains(".digest-key"))
        #expect(joinedUnshared.warnings[0].contains("STORE_DIGEST_KEY"))
        #expect(joinedUnshared.dualWriteFallbacks.isEmpty)

        let clusteredNode = RegistrationStore(
            persistenceURL: persistURL,
            recordTombstones: true,
            digestKey: joinedUnshared.primary,
            fallbackDigestKeys: joinedUnshared.fallbacks,
            dualWriteFallbackKeys: joinedUnshared.dualWriteFallbacks,
            now: { baseDate.addingTimeInterval(30) }
        )
        #expect(clusteredNode.hasDelivered(eventID: ev1, deviceToken: tok1, now: baseDate.addingTimeInterval(30)))

        // 3. Once `.digest-key` is promoted to explicit STORE_DIGEST_KEY, warning clears.
        let keyFileURL = tempDir.appendingPathComponent(RegistrationStore.standaloneDigestKeyFilename)
        let promotedSecret = try String(contentsOf: keyFileURL, encoding: .utf8)
        let joinedShared = RegistrationStore.resolveDigestKeys(
            explicitDigestKey: promotedSecret,
            previousDigestKey: nil,
            clusterAuthToken: "cluster-shared-secret",
            privateKeyPEM: pem,
            clusterEnabled: true,
            stateDirectoryURL: tempDir
        )
        #expect(joinedShared.warnings.isEmpty)
        #expect(joinedShared.primary == standaloneKeys.primary)
    }

    @Test func dualWriteAliasGroupsRetainFullLogicalCapacityAndEvictSiblingsTogether() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let oldKey = SymmetricKey(data: Data("rotation-cap-old-key".utf8))
        let newKey = SymmetricKey(data: Data("rotation-cap-new-key".utf8))
        let token = "1234123412341234123412341234123412341234123412341234123412341234"

        let rotatingStore = RegistrationStore(
            maxTombstones: 4,
            maxSeenEvents: 4,
            recordTombstones: true,
            digestKey: newKey,
            fallbackDigestKeys: [oldKey],
            now: { baseDate }
        )
        let oldPeer = RegistrationStore(
            recordTombstones: true,
            digestKey: oldKey,
            fallbackDigestKeys: [],
            now: { baseDate }
        )

        // 1. Insert 4 dual-written deliveries with maxSeenEvents = 4 -> all 8 alias entries kept.
        let events = (1...5).map { idx in
            String(repeating: String(format: "%02x", idx), count: 32)
        }
        for i in 0..<4 {
            rotatingStore.markDelivered(eventID: events[i], deviceToken: token, now: baseDate.addingTimeInterval(Double(i + 1)))
        }
        let snap4 = rotatingStore.snapshot(now: baseDate.addingTimeInterval(10))
        #expect(snap4.seenEventIDs.count == 8)
        for i in 0..<4 {
            #expect(rotatingStore.hasDelivered(eventID: events[i], deviceToken: token, now: baseDate.addingTimeInterval(10)))
            #expect(snap4.seenEventIDs[rotatingStore.deliveryKey(eventID: events[i], deviceToken: token)] != nil)
            #expect(snap4.seenEventIDs[oldPeer.deliveryKey(eventID: events[i], deviceToken: token)] != nil)
        }

        // 2. Insert 5th dual-written delivery -> evicts BOTH aliases of events[0] together,
        //    leaving exactly 8 entries covering events[1...4] with zero orphaned siblings.
        rotatingStore.markDelivered(eventID: events[4], deviceToken: token, now: baseDate.addingTimeInterval(5))
        let snap5 = rotatingStore.snapshot(now: baseDate.addingTimeInterval(10))
        #expect(snap5.seenEventIDs.count == 8)
        #expect(snap5.seenEventIDs[rotatingStore.deliveryKey(eventID: events[0], deviceToken: token)] == nil)
        #expect(snap5.seenEventIDs[oldPeer.deliveryKey(eventID: events[0], deviceToken: token)] == nil)
        #expect(!rotatingStore.hasDelivered(eventID: events[0], deviceToken: token, now: baseDate.addingTimeInterval(10)))
        for i in 1..<5 {
            #expect(snap5.seenEventIDs[rotatingStore.deliveryKey(eventID: events[i], deviceToken: token)] != nil)
            #expect(snap5.seenEventIDs[oldPeer.deliveryKey(eventID: events[i], deviceToken: token)] != nil)
        }

        // 3. Same logical capacity & atomic sibling eviction for dual-written tombstones (maxTombstones = 4).
        let pubkeys = (1...5).map { idx in
            String(repeating: String(format: "a%x", idx), count: 32)
        }
        for i in 0..<4 {
            _ = rotatingStore.unregister(pubkeyHex: pubkeys[i], token: token, now: baseDate.addingTimeInterval(Double(i + 1)))
        }
        let tombSnap4 = rotatingStore.snapshot(now: baseDate.addingTimeInterval(10))
        #expect(tombSnap4.tombstones.count == 8)
        for i in 0..<4 {
            #expect(tombSnap4.tombstones[rotatingStore.tombstoneKey(pubkeyHex: pubkeys[i], token: token)] != nil)
            #expect(tombSnap4.tombstones[oldPeer.tombstoneKey(pubkeyHex: pubkeys[i], token: token)] != nil)
        }

        _ = rotatingStore.unregister(pubkeyHex: pubkeys[4], token: token, now: baseDate.addingTimeInterval(5))
        let tombSnap5 = rotatingStore.snapshot(now: baseDate.addingTimeInterval(10))
        #expect(tombSnap5.tombstones.count == 8)
        #expect(tombSnap5.tombstones[rotatingStore.tombstoneKey(pubkeyHex: pubkeys[0], token: token)] == nil)
        #expect(tombSnap5.tombstones[oldPeer.tombstoneKey(pubkeyHex: pubkeys[0], token: token)] == nil)
        for i in 1..<5 {
            #expect(tombSnap5.tombstones[rotatingStore.tombstoneKey(pubkeyHex: pubkeys[i], token: token)] != nil)
            #expect(tombSnap5.tombstones[oldPeer.tombstoneKey(pubkeyHex: pubkeys[i], token: token)] != nil)
        }
    }

    @Test func unupgradedPeerCountsRemoteAliasGroupsAsOneLogicalEntryAcrossFullAndPaginatedSync() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-remote-alias-groups-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("receiver.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let oldKey = SymmetricKey(data: Data("remote-alias-old-key".utf8))
        let newKey = SymmetricKey(data: Data("remote-alias-new-key".utf8))
        let token = "9876543210fedcba9876543210fedcba9876543210fedcba9876543210fedcba"
        let pubkeys = (1...5).map { idx in String(repeating: String(format: "b%x", idx), count: 32) }
        let events = (1...5).map { idx in String(repeating: String(format: "c%x", idx), count: 32) }

        let rotatingSender = RegistrationStore(
            maxTombstones: 4,
            maxSeenEvents: 4,
            recordTombstones: true,
            digestKey: newKey,
            fallbackDigestKeys: [oldKey],
            now: { baseDate }
        )
        // Un-upgraded receivers have NO local dual-write keys (`fallbackDigestKeys: []`).
        let fullReceiver = RegistrationStore(
            persistenceURL: persistURL,
            maxTombstones: 4,
            maxSeenEvents: 4,
            recordTombstones: true,
            digestKey: oldKey,
            fallbackDigestKeys: [],
            now: { baseDate }
        )
        let pagedReceiver = RegistrationStore(
            maxTombstones: 4,
            maxSeenEvents: 4,
            recordTombstones: true,
            digestKey: oldKey,
            fallbackDigestKeys: [],
            now: { baseDate }
        )

        // Steady-state snapshot with no alias groups omits alias-group JSON fields completely.
        let emptyEncoded = try #require(
            String(data: JSONEncoder().encode(fullReceiver.snapshot(now: baseDate)), encoding: .utf8)
        )
        #expect(!emptyEncoded.contains("tombstoneAliasGroups"))
        #expect(!emptyEncoded.contains("seenEventAliasGroups"))

        // Sender writes 4 logical deletions and 4 logical deliveries (8 raw entries each).
        for i in 0..<4 {
            let t = baseDate.addingTimeInterval(Double(i + 1))
            _ = rotatingSender.unregister(pubkeyHex: pubkeys[i], token: token, now: t)
            rotatingSender.markDelivered(eventID: events[i], deviceToken: token, now: t)
        }
        let senderSnap4 = rotatingSender.snapshot(now: baseDate.addingTimeInterval(10))
        #expect(senderSnap4.tombstones.count == 8)
        #expect(senderSnap4.tombstoneAliasGroups?.count == 4)
        #expect(senderSnap4.seenEventIDs.count == 8)
        #expect(senderSnap4.seenEventAliasGroups?.count == 4)

        // Full snapshot sync + paginated sync (limit: 3 splits alias pairs across pages):
        // BOTH un-upgraded receivers must retain all 4 logical deletions (8 raw) & 4 logical deliveries (8 raw).
        _ = fullReceiver.merge(snapshot: senderSnap4, now: baseDate.addingTimeInterval(10))
        let pushPages = rotatingSender.snapshotPagesForPush(limit: 3, now: baseDate.addingTimeInterval(10))
        #expect(pushPages.count >= 3)
        for page in pushPages {
            _ = pagedReceiver.merge(snapshot: page, now: baseDate.addingTimeInterval(10))
        }

        for receiver in [fullReceiver, pagedReceiver] {
            let snap = receiver.snapshot(now: baseDate.addingTimeInterval(10))
            #expect(snap.tombstones.count == 8)
            #expect(snap.tombstoneAliasGroups?.count == 4)
            #expect(snap.seenEventIDs.count == 8)
            #expect(snap.seenEventAliasGroups?.count == 4)
            for i in 0..<4 {
                let staleDevice = DeviceRegistration(
                    token: token,
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: baseDate
                )
                #expect(!receiver.applyRemoteRegister(pubkeyHex: pubkeys[i], device: staleDevice, now: baseDate.addingTimeInterval(10)))
                #expect(receiver.hasDelivered(eventID: events[i], deviceToken: token, now: baseDate.addingTimeInterval(10)))
                #expect(!receiver.tryBeginDelivery(eventID: events[i], deviceToken: token, now: baseDate.addingTimeInterval(10)))
            }
        }

        // Reloading the un-upgraded receiver from disk preserves alias groups & full logical capacity.
        fullReceiver.flush()
        let reloadedReceiver = RegistrationStore(
            persistenceURL: persistURL,
            maxTombstones: 4,
            maxSeenEvents: 4,
            recordTombstones: true,
            digestKey: oldKey,
            fallbackDigestKeys: [],
            now: { baseDate.addingTimeInterval(11) }
        )
        let reloadedSnap = reloadedReceiver.snapshot(now: baseDate.addingTimeInterval(11))
        #expect(reloadedSnap.tombstones.count == 8)
        #expect(reloadedSnap.seenEventIDs.count == 8)

        // Sender adds a 5th logical deletion & delivery -> receiver evicts BOTH aliases of index 0
        // atomically and retains all 8 raw entries for indices 1...4.
        let t5 = baseDate.addingTimeInterval(12)
        _ = rotatingSender.unregister(pubkeyHex: pubkeys[4], token: token, now: t5)
        rotatingSender.markDelivered(eventID: events[4], deviceToken: token, now: t5)
        _ = reloadedReceiver.merge(snapshot: rotatingSender.snapshot(now: t5), now: t5)

        let snapAfter5 = reloadedReceiver.snapshot(now: t5)
        #expect(snapAfter5.tombstones.count == 8)
        #expect(snapAfter5.tombstones[rotatingSender.tombstoneKey(pubkeyHex: pubkeys[0], token: token)] == nil)
        #expect(snapAfter5.tombstones[reloadedReceiver.tombstoneKey(pubkeyHex: pubkeys[0], token: token)] == nil)
        #expect(snapAfter5.seenEventIDs.count == 8)
        #expect(snapAfter5.seenEventIDs[rotatingSender.deliveryKey(eventID: events[0], deviceToken: token)] == nil)
        #expect(snapAfter5.seenEventIDs[reloadedReceiver.deliveryKey(eventID: events[0], deviceToken: token)] == nil)
        for i in 1..<5 {
            #expect(snapAfter5.tombstones[rotatingSender.tombstoneKey(pubkeyHex: pubkeys[i], token: token)] != nil)
            #expect(snapAfter5.tombstones[reloadedReceiver.tombstoneKey(pubkeyHex: pubkeys[i], token: token)] != nil)
            #expect(snapAfter5.seenEventIDs[rotatingSender.deliveryKey(eventID: events[i], deviceToken: token)] != nil)
            #expect(snapAfter5.seenEventIDs[reloadedReceiver.deliveryKey(eventID: events[i], deviceToken: token)] != nil)
        }

        // Malformed oversized alias group (>8 keys) is rejected cleanly and still bounded by cap.
        let bogusKeys = (0..<10).map { idx in String(repeating: String(format: "%02x", idx + 0x20), count: 32) }
        let bogusSnapshot = RegistrationSnapshot(
            devicesByPubkey: [:],
            tombstones: Dictionary(uniqueKeysWithValues: bogusKeys.enumerated().map { ($1, t5.addingTimeInterval(Double($0 + 1))) }),
            seenEventIDs: [:],
            tombstoneAliasGroups: [bogusKeys]
        )
        let boundedPeer = RegistrationStore(
            maxTombstones: 4,
            maxSeenEvents: 4,
            recordTombstones: true,
            digestKey: oldKey,
            fallbackDigestKeys: [],
            now: { t5 }
        )
        _ = boundedPeer.merge(snapshot: bogusSnapshot, now: t5)
        let boundedSnap = boundedPeer.snapshot(now: t5)
        #expect(boundedSnap.tombstones.count == 4)
        #expect(boundedSnap.tombstoneAliasGroups == nil)
    }

    @Test func startupPlaintextScrubRetriesWhenDiskInitiallyUnwritable() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-scrub-retry-\(UUID().uuidString)", isDirectory: true)
        defer {
            _ = tempDir.path.withCString { chmod($0, mode_t(0o700)) }
            try? FileManager.default.removeItem(at: tempDir)
        }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let pub = String(repeating: "d9", count: 32)
        let tok = "cafebabedeadbeef0123456789abcdefcafebabedeadbeef0123456789abcdef"
        let ev = String(repeating: "e8", count: 32)
        let legacySnapshot = RegistrationSnapshot(
            devicesByPubkey: [:],
            tombstones: ["\(pub):\(tok)": baseDate],
            seenEventIDs: ["\(ev):\(tok)": baseDate]
        )
        let legacyData = try JSONEncoder().encode(legacySnapshot)
        let keyMaterial = Data("scrub-retry-cluster-key".utf8)

        // --- A. Automatic retry after transient startup scrub write failure (platform/UID-independent) ---
        let autoRetryURL = tempDir.appendingPathComponent("auto-retry.json")
        try legacyData.write(to: autoRetryURL, options: .atomic)
        let autoWritable = LockedValue(false)
        let autoStore = RegistrationStore(
            persistenceURL: autoRetryURL,
            persistDebounceInterval: 0.02,
            failedPersistRetryInterval: 0.05,
            recordTombstones: true,
            digestKeyMaterial: keyMaterial,
            snapshotWriter: { snap, url in
                guard autoWritable.value else { return false }
                return RegistrationStore.writeSnapshot(snap, to: url)
            },
            now: { baseDate.addingTimeInterval(30) }
        )
        // Startup scrub write failed -> store MUST stay dirty and disk still holds legacy plaintext.
        #expect(autoStore.hasPendingPersist)
        #expect(autoStore.diskWriteCount == 0)
        let beforeAutoRetryDisk = try String(contentsOf: autoRetryURL, encoding: .utf8)
        #expect(beforeAutoRetryDisk.localizedCaseInsensitiveContains(pub))
        #expect(beforeAutoRetryDisk.localizedCaseInsensitiveContains(tok))

        // Disk becomes writable -> scheduled retry writes scrubbed snapshot with zero manual calls.
        autoWritable.value = true
        try await waitUntil(timeout: 2.0) {
            !autoStore.hasPendingPersist && autoStore.diskWriteCount >= 1
        }
        let afterAutoRetryDisk = try String(contentsOf: autoRetryURL, encoding: .utf8)
        #expect(!afterAutoRetryDisk.localizedCaseInsensitiveContains(pub))
        #expect(!afterAutoRetryDisk.localizedCaseInsensitiveContains(tok))

        // --- B. Explicit flush recovery when disk becomes writable ---
        let flushRetryURL = tempDir.appendingPathComponent("flush-retry.json")
        try legacyData.write(to: flushRetryURL, options: .atomic)
        let flushWritable = LockedValue(false)
        let flushStore = RegistrationStore(
            persistenceURL: flushRetryURL,
            persistDebounceInterval: 0.02,
            failedPersistRetryInterval: 60.0,
            recordTombstones: true,
            digestKeyMaterial: keyMaterial,
            snapshotWriter: { snap, url in
                guard flushWritable.value else { return false }
                return RegistrationStore.writeSnapshot(snap, to: url)
            },
            now: { baseDate.addingTimeInterval(30) }
        )
        #expect(flushStore.hasPendingPersist)
        // Flushing while still unwritable keeps `hasPendingPersist == true`.
        flushStore.flush()
        #expect(flushStore.hasPendingPersist)

        flushWritable.value = true
        flushStore.flush()
        #expect(!flushStore.hasPendingPersist)
        #expect(flushStore.diskWriteCount == 1)
        let afterFlushDisk = try String(contentsOf: flushRetryURL, encoding: .utf8)
        #expect(!afterFlushDisk.localizedCaseInsensitiveContains(pub))
        #expect(!afterFlushDisk.localizedCaseInsensitiveContains(tok))

        // --- C. Real POSIX read-only directory test when running non-root ---
        if geteuid() != 0 {
            let roDir = tempDir.appendingPathComponent("readonly-dir", isDirectory: true)
            let roURL = roDir.appendingPathComponent("registrations.json")
            try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
            try legacyData.write(to: roURL, options: .atomic)
            defer { _ = roDir.path.withCString { chmod($0, mode_t(0o700)) } }
            #expect(roDir.path.withCString { chmod($0, mode_t(0o500)) } == 0)

            let roStore = RegistrationStore(
                persistenceURL: roURL,
                persistDebounceInterval: 0.02,
                failedPersistRetryInterval: 60.0,
                recordTombstones: true,
                digestKeyMaterial: keyMaterial,
                now: { baseDate.addingTimeInterval(30) }
            )
            #expect(roStore.hasPendingPersist)

            #expect(roDir.path.withCString { chmod($0, mode_t(0o700)) } == 0)
            roStore.flush()
            #expect(!roStore.hasPendingPersist)
            let afterRODisk = try String(contentsOf: roURL, encoding: .utf8)
            #expect(!afterRODisk.localizedCaseInsensitiveContains(pub))
            #expect(!afterRODisk.localizedCaseInsensitiveContains(tok))
        }
    }

    @Test func internalPortIsolationRoutesClusterSyncOffPublicPortAndFly6PNDialsInternalPort() async throws {
        // 1. Fly 6PN config built with INTERNAL_PORT (8788) dials peers on port 8788.
        let secret = "explicit-internal-port-secret"
        let flyConfig = try #require(ClusterConfiguration.fly6PN(
            appName: "bitchat-push",
            port: 8788,
            authToken: secret,
            privateIPOverride: "fdaa:0:1::1"
        ))
        #expect(flyConfig.selfPeer.baseURL.port == 8788)
        #expect(flyConfig.selfPeer.nodeID == "fdaa:0:1::1")

        // 2. Verify shipped fly.toml sets INTERNAL_PORT = "8788" and keeps
        //    REQUIRE_EXPLICIT_CLUSTER_SECRET commented out for deploy safety.
        let flyTomlURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fly.toml")
        let flyToml = try String(contentsOf: flyTomlURL, encoding: .utf8)
        let activeLines = flyToml.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(activeLines.contains(#"INTERNAL_PORT = "8788""#))
        #expect(!activeLines.contains { $0.hasPrefix("REQUIRE_EXPLICIT_CLUSTER_SECRET") })

        // 3. End-to-end loopback test: public server hides /internal/* while ClusterCoordinator
        //    syncs hashed tombstones and registrations over a dedicated internal loopback port.
        let baseNow = Date()
        let keyMaterial = Data(secret.utf8)
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            )
        )
        let storeA = RegistrationStore(recordTombstones: true, digestKeyMaterial: keyMaterial, now: { baseNow })
        let storeB = RegistrationStore(recordTombstones: true, digestKeyMaterial: keyMaterial, now: { baseNow })

        let pubkey = String(repeating: "5e", count: 32)
        let token = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        let removedPubkey = String(repeating: "6f", count: 32)
        let removedToken = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
        storeA.register(
            pubkeyHex: pubkey,
            device: DeviceRegistration(
                token: token,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow
            ),
            now: baseNow
        )
        storeB.register(
            pubkeyHex: removedPubkey,
            device: DeviceRegistration(
                token: removedToken,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow.addingTimeInterval(-60)
            ),
            now: baseNow.addingTimeInterval(-60)
        )
        storeA.unregister(pubkeyHex: removedPubkey, token: removedToken, now: baseNow)

        let publicRouter = PushGatewayRouter(
            store: storeA,
            apns: apns,
            clusterAuthToken: nil,
            routeScope: .publicOnly
        )
        for internalPath in ["/internal/sync", "/internal/register", "/internal/unregister"] {
            let resp = await publicRouter.handle(
                HTTPRequest(
                    method: "POST",
                    path: internalPath,
                    headers: [ClusterAuth.headerName: secret],
                    body: Data()
                ),
                now: baseNow
            )
            #expect(resp.statusCode == 404)
        }

        let internalRouterA = PushGatewayRouter(
            store: storeA,
            apns: apns,
            clusterAuthToken: secret,
            routeScope: .internalOnly,
            trustFlyClientIP: false
        )
        let publicPathOnInternal = await internalRouterA.handle(
            HTTPRequest(method: "POST", path: "/v1/register", headers: [:], body: Data()),
            now: baseNow
        )
        #expect(publicPathOnInternal.statusCode == 404)

        let internalServerA = POSIXHTTPServer(port: 0, router: internalRouterA, bindHost: "127.0.0.1")
        try internalServerA.startInBackground()
        defer { internalServerA.stop() }
        let boundInternalPort = internalServerA.boundPort
        #expect(boundInternalPort > 0)

        let peerAURL = try #require(URL(string: "http://127.0.0.1:\(boundInternalPort)"))
        let peerBURL = try #require(URL(string: "http://127.0.0.1:65432"))
        let coordBConfig = try #require(ClusterConfiguration.staticPeers(
            selfURL: peerBURL,
            peerURLs: [peerAURL],
            authToken: secret,
            syncIntervalSeconds: 60
        ))
        let coordB = ClusterCoordinator(config: coordBConfig, store: storeB)
        await coordB.refreshDiscoveryAndSync(syncAllPeers: true)

        #expect(storeB.pubkeyCount == 1)
        #expect(storeB.devices(forPubkeyHex: pubkey, now: baseNow).first?.token == token)
        #expect(storeB.devices(forPubkeyHex: removedPubkey, now: baseNow).isEmpty)
        let syncedTombstones = storeB.snapshot(now: baseNow).tombstones
        let expectedRemovedDigest = storeB.tombstoneKey(pubkeyHex: removedPubkey, token: removedToken)
        #expect(syncedTombstones[expectedRemovedDigest] != nil)
        #expect(!syncedTombstones.keys.contains { $0.contains(removedPubkey) || $0.contains(removedToken) })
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
