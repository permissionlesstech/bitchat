//
// RelayWatcherPerfStabilityTests.swift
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

struct RelayWatcherPerfStabilityTests {
    private final class LockedList<Element: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Element] = []
        func append(_ value: Element) { lock.withLock { values.append(value) } }
        var snapshot: [Element] { lock.withLock { values } }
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

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        pollMs: Int = 5,
        _ condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(pollMs))
        }
    }

    private func makeSignedGiftWrap(
        subID: String,
        recipientPubkey: String,
        createdAt: Int,
        content: String
    ) throws -> (frame: String, eventID: String) {
        let key = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let tags: [[String]] = [["p", recipientPubkey]]
        let serialized: [Any] = [0, pubkeyHex, createdAt, 1059, tags, content]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let id = digest.map { String(format: "%02x", $0) }.joined()
        let sig = try key.sign(message: Array(digest), auxiliaryRand: [UInt8](repeating: 3, count: 32))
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
        let frameData = try JSONSerialization.data(withJSONObject: ["EVENT", subID, event])
        let frame = try #require(String(bytes: frameData, encoding: .utf8))
        return (frame, id)
    }

    @Test("RelayWatcher emits gw_oversized for >4 KiB ciphertexts without retaining full payload and sweeps expired keys off-path")
    func oversizedCiphertextAndPrunedSubscriptionSweep() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let currentNow = LockedValue(baseDate)
        let getNow: @Sendable () -> Date = { currentNow.value }

        let store = RegistrationStore(registrationTTL: RegistrationStore.defaultRegistrationTTL, now: getNow)
        let capturedBodies = LockedList<Data>()
        let p256 = P256.Signing.PrivateKey()
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if let body = req.httpBody {
                    capturedBodies.append(body)
                }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )

        let activeRecipient = String(repeating: "a", count: 64)
        let expiringRecipient = String(repeating: "b", count: 64)
        store.register(
            pubkeyHex: activeRecipient,
            device: DeviceRegistration(
                token: "deadbeef01020304",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate.addingTimeInterval(2 * 24 * 60 * 60)
            ),
            now: baseDate.addingTimeInterval(2 * 24 * 60 * 60)
        )
        store.register(
            pubkeyHex: expiringRecipient,
            device: DeviceRegistration(
                token: "cafebabe01020304",
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseDate
            ),
            now: baseDate
        )

        let relayFrames = LockedList<String>()
        let watcher = RelayWatcher(relayURLs: [], store: store, apns: apns, now: getNow)
        watcher.start()
        defer { watcher.stop() }

        let relayKey = "wss://relay.example"
        let subID = try #require(watcher.attachSimulatedRelay(key: relayKey) { relayFrames.append($0) })
        watcher.handleRelayMessage(#"["EOSE","\#(subID)"]"#, fromRelay: relayKey)

        // 1. Oversized 32 KiB ciphertext still produces gw_oversized: true within APNs 4 KiB cap.
        let bigCiphertext = String(repeating: "Z", count: 32 * 1024)
        let (bigFrame, bigID) = try makeSignedGiftWrap(
            subID: subID,
            recipientPubkey: activeRecipient,
            createdAt: Int(baseDate.timeIntervalSince1970),
            content: bigCiphertext
        )
        watcher.handleRelayMessage(bigFrame, fromRelay: relayKey)
        try await waitUntil { capturedBodies.snapshot.count == 1 }
        #expect(store.hasSeenEvent(bigID))
        let body = try #require(capturedBodies.snapshot.first)
        #expect(body.count <= APNSClient.maxAPNSBodyBytes)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["gw"] == nil)
        #expect(json["gw_oversized"] as? Bool == true)

        // 2. Expiring recipient triggers background subscription refresh when a late frame arrives.
        currentNow.value = baseDate.addingTimeInterval(30 * 24 * 60 * 60 + 60)
        let (expiredFrame, _) = try makeSignedGiftWrap(
            subID: subID,
            recipientPubkey: expiringRecipient,
            createdAt: Int(getNow().timeIntervalSince1970),
            content: "short"
        )
        let frameCountBefore = relayFrames.snapshot.count
        watcher.handleRelayMessage(expiredFrame, fromRelay: relayKey)
        try await waitUntil { relayFrames.snapshot.count > frameCountBefore }
        let refreshedReq = try #require(relayFrames.snapshot.dropFirst(frameCountBefore).first { $0.hasPrefix(#"["REQ""#) })
        #expect(refreshedReq.contains(activeRecipient))
        #expect(!refreshedReq.contains(expiringRecipient))
    }

    private func makeTestAPNS() throws -> APNSClient {
        let p256 = P256.Signing.PrivateKey()
        return try APNSClient(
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
    }

    private func makeDevice(_ token: String, updatedAt: Date, sandbox: Bool = false) -> DeviceRegistration {
        DeviceRegistration(
            token: token,
            platform: "ios",
            bundleID: "chat.bitchat",
            sandbox: sandbox,
            silentOnly: false,
            updatedAt: updatedAt
        )
    }

    @Test("G1: Full maxPubkeys=2 stores back off unresolved capacity conflicts instead of spinning, and headroom converges production caps")
    func g1ClusterCapacityConvergenceAndConflictBackoff() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let secret = "g1-capacity-secret-0123456789"
        let apns = try makeTestAPNS()

        // Part A: Strict cap (maxPubkeys: 2, headroom: 0) must NOT spin forever on repeated sync ticks.
        let storeA = RegistrationStore(maxPubkeys: 2, now: { baseDate })
        let storeB = RegistrationStore(maxPubkeys: 2, now: { baseDate })
        let pk1 = String(format: "%064x", 1)
        let pk2 = String(format: "%064x", 2)
        let pk3 = String(format: "%064x", 3)
        let tok1 = String(format: "a%063x", 1)
        let tok2 = String(format: "b%063x", 2)
        let tok3 = String(format: "c%063x", 3)

        #expect(storeA.register(pubkeyHex: pk1, device: makeDevice(tok1, updatedAt: baseDate), now: baseDate))
        #expect(storeA.register(pubkeyHex: pk2, device: makeDevice(tok2, updatedAt: baseDate), now: baseDate))
        #expect(storeB.register(pubkeyHex: pk1, device: makeDevice(tok1, updatedAt: baseDate), now: baseDate))
        #expect(storeB.register(pubkeyHex: pk3, device: makeDevice(tok3, updatedAt: baseDate), now: baseDate))

        let peerA = ClusterPeer(nodeID: "fdaa:0:91::1", baseURL: URL(string: "http://[fdaa:0:91::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:91::2", baseURL: URL(string: "http://[fdaa:0:91::2]:8788")!)
        let routerB = PushGatewayRouter(store: storeB, apns: apns, clusterAuthToken: secret, routeScope: .internalOnly)

        let requestCount = LockedValue(0)
        let coordA = ClusterCoordinator(
            config: ClusterConfiguration(selfPeer: peerA, authToken: secret, peerDiscovery: { [peerA, peerB] }),
            store: storeA,
            sendRequest: { request in
                requestCount.value += 1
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
                    now: baseDate
                )
                return (resp.body, resp.statusCode)
            }
        )

        // Tick 1: probe + initial exchange detects capacity conflict and records backoff.
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(requestCount.value == 2)
        #expect(storeA.pubkeyCount == 2)
        #expect(storeB.pubkeyCount == 2)

        // Ticks 2..6: MUST complete in exactly 1 tiny digest probe per tick (zero full sync spin!).
        let beforeTicks = requestCount.value
        for _ in 0..<5 {
            await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        }
        #expect(requestCount.value - beforeTicks == 5)

        // Unregistering pk1 frees capacity and changes A's digest -> conflict clears and stores converge to {pk2, pk3}!
        _ = storeA.unregister(pubkeyHex: pk1, token: tok1, now: baseDate.addingTimeInterval(5))
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(Set(storeA.allRegisteredPubkeys) == Set([pk2, pk3]))
        #expect(Set(storeB.allRegisteredPubkeys) == Set([pk2, pk3]))

        // Post-convergence tick is again a single tiny probe.
        let beforeConverged = requestCount.value
        await coordA.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(requestCount.value - beforeConverged == 1)

        // Part B: Production-scale cap (maxPubkeys >= 32) provides bounded replication headroom while keeping local /v1 cap strict.
        let prodA = RegistrationStore(maxPubkeys: 32, now: { baseDate })
        let prodB = RegistrationStore(maxPubkeys: 32, now: { baseDate })
        #expect(prodA.replicationMaxPubkeys > prodA.maxPubkeys)
        for i in 1...31 {
            let pk = String(format: "%064x", i)
            let dev = makeDevice(String(format: "d%063x", i), updatedAt: baseDate)
            _ = prodA.register(pubkeyHex: pk, device: dev, now: baseDate)
            _ = prodB.register(pubkeyHex: pk, device: dev, now: baseDate)
        }
        let boundaryA = String(format: "%064x", 100)
        let boundaryB = String(format: "%064x", 200)
        _ = prodA.register(pubkeyHex: boundaryA, device: makeDevice(String(format: "e%063x", 100), updatedAt: baseDate), now: baseDate)
        _ = prodB.register(pubkeyHex: boundaryB, device: makeDevice(String(format: "f%063x", 200), updatedAt: baseDate), now: baseDate)
        // Local client admission is strictly capped at 32.
        #expect(prodA.registerChecked(pubkeyHex: String(format: "%064x", 300), device: makeDevice(String(format: "9%063x", 300), updatedAt: baseDate), now: baseDate) == .capacityReached)
        // Peer snapshot merge converges both replicas to 33 via replication headroom!
        _ = prodA.merge(snapshot: prodB.snapshot(now: baseDate), now: baseDate)
        _ = prodB.merge(snapshot: prodA.snapshot(now: baseDate), now: baseDate)
        #expect(prodA.pubkeyCount == 33)
        #expect(prodB.pubkeyCount == 33)
        #expect(prodA.syncDigests(now: baseDate) == prodB.syncDigests(now: baseDate))
    }

    @Test("G2: Obsolete remote seenEventIDs at cap are skipped without mutating or dirtying the store")
    func g2ObsoleteSeenEventsAtCapDoNotMutateOrDirtyStore() throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-g2-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(persistenceURL: persistURL, persistDebounceInterval: 5.0, now: { baseDate.addingTimeInterval(20_000) })
        // Fill to exact maxSeenEvents (8,192) with timestamps in [baseDate + 1000, baseDate + 9191].
        for i in 0..<8_192 {
            _ = store.markEventSeenIfNew("live-evt-\(i)", now: baseDate.addingTimeInterval(1_000 + Double(i)))
        }
        store.flush()
        #expect(store.diskWriteCount == 1)
        let digestsBefore = store.syncDigests(now: baseDate.addingTimeInterval(20_000))

        // Merge 1,000 strictly older seen events (timestamps < baseDate + 1000).
        var obsoleteSeen: [String: Date] = [:]
        for i in 0..<1_000 {
            obsoleteSeen["obsolete-evt-\(i):\(String(format: "%064x", i + 1))"] = baseDate.addingTimeInterval(Double(i))
        }
        let changed = store.merge(
            snapshot: RegistrationSnapshot(seenEventIDs: obsoleteSeen),
            now: baseDate.addingTimeInterval(20_000)
        )
        #expect(!changed)
        #expect(store.syncDigests(now: baseDate.addingTimeInterval(20_000)) == digestsBefore)
        #expect(!store.hasSeenEvent("obsolete-evt-0", now: baseDate.addingTimeInterval(20_000)))
        // Store must NOT have been dirtied (flush performs zero disk writes).
        store.flush()
        #expect(store.diskWriteCount == 1)

        // A genuinely newer event DOES evict the oldest and mutate the store.
        let newerSnap = RegistrationSnapshot(seenEventIDs: ["brand-new-evt": baseDate.addingTimeInterval(15_000)])
        _ = store.merge(snapshot: newerSnap, now: baseDate.addingTimeInterval(20_000))
        #expect(store.hasSeenEvent("brand-new-evt", now: baseDate.addingTimeInterval(20_000)))
        #expect(!store.hasSeenEvent("live-evt-0", now: baseDate.addingTimeInterval(20_000)))
        #expect(store.syncDigests(now: baseDate.addingTimeInterval(20_000)).seenEvents != digestsBefore.seenEvents)
        #expect(store.syncDigests(now: baseDate.addingTimeInterval(20_000)) == store.recomputedSyncDigestsForTesting(now: baseDate.addingTimeInterval(20_000)))
    }

    @Test("G3: Incremental MultisetHash256 matches full recomputation across all mutations and push-only ACK omits digests")
    func g3IncrementalMultisetHashAndPushAckDigestSuppression() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-g3-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RegistrationStore(
            persistenceURL: persistURL,
            registrationTTL: 120,
            seenEventTTL: 120,
            persistDebounceInterval: 0.05,
            now: { clock.value }
        )

        func verifyMatches(_ label: String) {
            let inc = store.syncDigests(now: clock.value)
            let full = store.recomputedSyncDigestsForTesting(now: clock.value)
            #expect(inc == full, "Digest mismatch after \(label)")
        }

        verifyMatches("initial empty")

        let pk1 = String(format: "%064x", 1)
        let pk2 = String(format: "%064x", 2)
        // Register 10 devices on pk1 (exceeds maxDevicesPerPubkey=8 -> tests eviction subtraction!).
        for i in 0..<10 {
            let tok = String(format: "a%063x", i + 1)
            _ = store.register(pubkeyHex: pk1, device: makeDevice(tok, updatedAt: baseDate.addingTimeInterval(Double(i))), now: baseDate.addingTimeInterval(Double(i)))
        }
        verifyMatches("register + maxDevicesPerPubkey eviction")

        // Update existing device with case-insensitive token and changed sandbox flag.
        let tok9 = String(format: "a%063x", 9)
        _ = store.register(pubkeyHex: pk1, device: makeDevice(tok9.uppercased(), updatedAt: baseDate.addingTimeInterval(20), sandbox: true), now: baseDate.addingTimeInterval(20))
        verifyMatches("device update")

        // Unregister one device, then re-register it (removes tombstone + inserts device).
        _ = store.unregister(pubkeyHex: pk1, token: tok9, now: baseDate.addingTimeInterval(25))
        verifyMatches("unregister")
        _ = store.register(pubkeyHex: pk1, device: makeDevice(tok9, updatedAt: baseDate.addingTimeInterval(25)), now: baseDate.addingTimeInterval(25))
        verifyMatches("re-register over tombstone")

        // Remote register, remote unregister, markDelivered, markEventSeenIfNew.
        let tok2 = String(format: "b%063x", 2)
        _ = store.applyRemoteRegister(pubkeyHex: pk2, device: makeDevice(tok2, updatedAt: baseDate.addingTimeInterval(30)), now: baseDate.addingTimeInterval(30))
        verifyMatches("applyRemoteRegister")
        store.markDelivered(eventID: "evt-1", deviceToken: tok2, now: baseDate.addingTimeInterval(30))
        _ = store.markEventSeenIfNew("evt-2", now: baseDate.addingTimeInterval(31))
        verifyMatches("seen events")
        _ = store.applyRemoteUnregister(pubkeyHex: pk2, token: tok2, deletedAt: baseDate.addingTimeInterval(35), now: baseDate.addingTimeInterval(35))
        verifyMatches("applyRemoteUnregister")

        // Merge snapshot with devices, tombstones, and seen events.
        let pk3 = String(format: "%064x", 3)
        let tok3 = String(format: "c%063x", 3)
        _ = store.merge(
            snapshot: RegistrationSnapshot(
                devicesByPubkey: [pk3: [makeDevice(tok3, updatedAt: baseDate.addingTimeInterval(40))]],
                tombstones: [RegistrationStore.tombstoneKey(pubkeyHex: pk1, token: String(format: "a%063x", 5)): baseDate.addingTimeInterval(40)],
                seenEventIDs: ["evt-merged": baseDate.addingTimeInterval(40)]
            ),
            now: baseDate.addingTimeInterval(40)
        )
        verifyMatches("merge")

        // Flush + reload from disk.
        store.flush()
        let reloaded = RegistrationStore(
            persistenceURL: persistURL,
            registrationTTL: 120,
            seenEventTTL: 120,
            now: { clock.value }
        )
        #expect(reloaded.syncDigests(now: clock.value) == reloaded.recomputedSyncDigestsForTesting(now: clock.value))
        #expect(reloaded.syncDigests(now: clock.value) == store.syncDigests(now: clock.value))

        // Prune partial and full TTL expiry.
        clock.value = baseDate.addingTimeInterval(130)
        _ = store.devices(forPubkeyHex: pk1, now: clock.value)
        verifyMatches("pruneSinglePubkeyLocked")
        _ = store.pruneExpired(now: baseDate.addingTimeInterval(200))
        clock.value = baseDate.addingTimeInterval(200)
        verifyMatches("pruneExpired")

        // HTTPServer push-only ACK omits digests while digest probe preserves digests.
        let secret = "g3-secret-0123456789"
        let router = PushGatewayRouter(store: reloaded, apns: try makeTestAPNS(), clusterAuthToken: secret, routeScope: .internalOnly)
        let probeBody = try JSONEncoder().encode(ClusterSyncRequest(paginated: true, pushSnapshot: nil, pull: false))
        let probeResp = await router.handle(
            HTTPRequest(method: "POST", path: "/internal/sync", headers: [ClusterAuth.headerName: secret], body: probeBody),
            now: baseDate.addingTimeInterval(40)
        )
        #expect(probeResp.statusCode == 200)
        let decodedProbe = try JSONDecoder().decode(ClusterSyncResponse.self, from: probeResp.body)
        #expect(decodedProbe.digests == reloaded.syncDigests(now: baseDate.addingTimeInterval(40)))

        let pushOnlyBody = try JSONEncoder().encode(
            ClusterSyncRequest(
                paginated: true,
                pushSnapshot: RegistrationSnapshot(seenEventIDs: ["evt-push-ack": baseDate.addingTimeInterval(41)]),
                pull: false
            )
        )
        let pushAckResp = await router.handle(
            HTTPRequest(method: "POST", path: "/internal/sync", headers: [ClusterAuth.headerName: secret], body: pushOnlyBody),
            now: baseDate.addingTimeInterval(41)
        )
        #expect(pushAckResp.statusCode == 200)
        let decodedPushAck = try JSONDecoder().decode(ClusterSyncResponse.self, from: pushAckResp.body)
        #expect(decodedPushAck.digests == nil)
    }

    @Test("G4: Known-tombstone fast path skips already-known tombstones while handling legacy keys and newer timestamps")
    func g4KnownTombstoneFastPathPreservesLegacyAndNewerTimestamps() {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let store = RegistrationStore(now: { baseDate })
        let pk1 = String(format: "%064x", 1)
        let tok1 = String(format: "a%063x", 1)
        let pk2 = String(format: "%064x", 2)
        let tok2 = String(format: "b%063x", 2)

        _ = store.unregister(pubkeyHex: pk1, token: tok1, now: baseDate)
        _ = store.register(pubkeyHex: pk2, device: makeDevice(tok2, updatedAt: baseDate), now: baseDate)

        let canonicalKey1 = RegistrationStore.tombstoneKey(pubkeyHex: pk1, token: tok1)
        let digestBefore = store.syncDigests(now: baseDate)

        // Known canonical tombstone at equal/older timestamp -> fast-path skip (no digest change).
        _ = store.merge(
            snapshot: RegistrationSnapshot(tombstones: [canonicalKey1: baseDate]),
            now: baseDate.addingTimeInterval(1)
        )
        #expect(store.syncDigests(now: baseDate.addingTimeInterval(1)) == digestBefore)

        // Newer timestamp on known canonical tombstone + legacy `pubkey:token` tombstone -> both apply cleanly!
        let changed = store.merge(
            snapshot: RegistrationSnapshot(tombstones: [
                canonicalKey1: baseDate.addingTimeInterval(50),
                "\(pk2):\(tok2)": baseDate.addingTimeInterval(10)
            ]),
            now: baseDate.addingTimeInterval(60)
        )
        #expect(changed)
        #expect(store.devices(forPubkeyHex: pk2, now: baseDate.addingTimeInterval(60)).isEmpty)
        let snap = store.snapshot(now: baseDate.addingTimeInterval(60))
        #expect(snap.tombstones[canonicalKey1] == baseDate.addingTimeInterval(50))
        #expect(snap.tombstones[RegistrationStore.tombstoneKey(pubkeyHex: pk2, token: tok2)] == baseDate.addingTimeInterval(10))
        #expect(store.syncDigests(now: baseDate.addingTimeInterval(60)) == store.recomputedSyncDigestsForTesting(now: baseDate.addingTimeInterval(60)))
    }

    @Test("G5: deviceOrderHeap expires staggered and updated devices accurately")
    func g5DeviceOrderHeapExpiresAccurately() {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = LockedValue(baseDate)
        let store = RegistrationStore(registrationTTL: 100, now: { clock.value })

        // 150 devices at T0 (will expire at T0 + 110).
        for i in 1...150 {
            let pk = String(format: "1%063x", i)
            let tok = String(format: "a%063x", i)
            _ = store.register(pubkeyHex: pk, device: makeDevice(tok, updatedAt: baseDate), now: baseDate)
        }
        // 100 devices registered at T0 then refreshed at T0 + 50 (stale heap entries at T0 must NOT expire them at T0 + 110!).
        for i in 1...100 {
            let pk = String(format: "2%063x", i)
            let tok = String(format: "b%063x", i)
            _ = store.register(pubkeyHex: pk, device: makeDevice(tok, updatedAt: baseDate), now: baseDate)
            _ = store.register(pubkeyHex: pk, device: makeDevice(tok, updatedAt: baseDate.addingTimeInterval(50)), now: baseDate.addingTimeInterval(50))
        }
        // 50 pubkeys with 2 devices: one at T0 (expires) and one at T0 + 60 (survives).
        for i in 1...50 {
            let pk = String(format: "3%063x", i)
            _ = store.register(pubkeyHex: pk, device: makeDevice(String(format: "c%063x", i), updatedAt: baseDate), now: baseDate)
            _ = store.register(pubkeyHex: pk, device: makeDevice(String(format: "d%063x", i), updatedAt: baseDate.addingTimeInterval(60)), now: baseDate.addingTimeInterval(60))
        }

        clock.value = baseDate.addingTimeInterval(110)
        let removed = store.pruneExpired(now: clock.value)
        // 150 single-device pubkeys + 50 older devices on 2-device pubkeys = 200 removed devices.
        #expect(removed == 200)
        #expect(store.pubkeyCount == 150) // 100 refreshed + 50 dual-device pubkeys
        #expect(store.devices(forPubkeyHex: String(format: "1%063x", 1), now: clock.value).isEmpty)
        #expect(store.devices(forPubkeyHex: String(format: "2%063x", 1), now: clock.value).count == 1)
        #expect(store.devices(forPubkeyHex: String(format: "3%063x", 1), now: clock.value).count == 1)
        #expect(store.syncDigests(now: clock.value) == store.recomputedSyncDigestsForTesting(now: clock.value))

        // Repeat prune with nothing expired exits cleanly with 0 removals.
        #expect(store.pruneExpired(now: baseDate.addingTimeInterval(115)) == 0)
    }

    @Test("G6: AsyncDeliveryLimiter preserves FIFO ordering with O(1) cancellation tombstones and RelayIngressBudget caps bytes")
    func g6AsyncDeliveryLimiterAndIngressBudget() async throws {
        // 1. Strict FIFO ordering with middle cancellations + compaction.
        let limiter = RelayWatcher.AsyncDeliveryLimiter(limit: 1)
        #expect(await limiter.acquire())

        let order = LockedList<Int>()
        var tasks: [Task<Bool, Never>] = []
        for idx in 0..<6 {
            let t = Task {
                let ok = await limiter.acquire()
                if ok {
                    order.append(idx)
                    limiter.release()
                }
                return ok
            }
            tasks.append(t)
            // Yield briefly so each waiter enqueues in strict deterministic order 0..5.
            try await Task.sleep(for: .milliseconds(5))
        }

        // Cancel waiters 1 and 3 before releasing slot 0.
        tasks[1].cancel()
        tasks[3].cancel()
        #expect(await tasks[1].value == false)
        #expect(await tasks[3].value == false)

        // Release initial slot; remaining waiters must wake in strict FIFO order [0, 2, 4, 5].
        limiter.release()
        #expect(await tasks[0].value == true)
        #expect(await tasks[2].value == true)
        #expect(await tasks[4].value == true)
        #expect(await tasks[5].value == true)
        #expect(order.snapshot == [0, 2, 4, 5])

        // 2. Tombstone compaction under mass cancellation prevents unbounded queue growth.
        #expect(await limiter.acquire())
        var burstTasks: [Task<Bool, Never>] = []
        for _ in 0..<200 {
            burstTasks.append(Task {
                let ok = await limiter.acquire()
                if ok { limiter.release() }
                return ok
            })
        }
        try await waitUntil(timeout: 2.0) { limiter.queuedSlotCountForTesting >= 200 }
        for i in 0..<195 {
            burstTasks[i].cancel()
        }
        for i in 0..<195 {
            #expect(await burstTasks[i].value == false)
        }
        #expect(limiter.queuedSlotCountForTesting <= 64)
        limiter.release()
        for i in 195..<200 {
            #expect(await burstTasks[i].value == true)
        }
        #expect(limiter.queuedSlotCountForTesting == 0)

        // 3. RelayIngressBudget enforces byte ceiling on EVENT frames while reserving headroom for EOSE/CLOSED.
        let budget = RelayWatcher.RelayIngressBudget(maxQueuedBytes: 1024, controlReserveBytes: 256)
        #expect(budget.tryReserve(byteCount: 512, isControlFrame: false))
        #expect(budget.tryReserve(byteCount: 512, isControlFrame: false))
        #expect(!budget.tryReserve(byteCount: 512, isControlFrame: false))
        #expect(budget.totalDroppedFrames == 1)
        #expect(budget.tryReserve(byteCount: 32, isControlFrame: true))
        budget.release(byteCount: 512)
        #expect(budget.tryReserve(byteCount: 256, isControlFrame: false))
    }

    @Test("G7: snapshotPage binary search, incremental chunk refresh, and append-only WAL compaction")
    func g7SnapshotPagePaginationIncrementalChunksAndWAL() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. snapshotPage binary-search pagination returns exact sorted pages matching full snapshot.
        let pageStore = RegistrationStore(now: { baseDate })
        for i in 1...180 {
            let pk = String(format: "%064x", i)
            _ = pageStore.register(pubkeyHex: pk, device: makeDevice(String(format: "a%063x", i), updatedAt: baseDate), now: baseDate)
        }
        for i in 1...75 {
            _ = pageStore.unregister(pubkeyHex: String(format: "9%063x", i), token: String(format: "f%063x", i), now: baseDate)
        }
        for i in 1...110 {
            _ = pageStore.markEventSeenIfNew(String(format: "e%063x", i), now: baseDate.addingTimeInterval(Double(i)))
        }

        var collectedDevices: [String: [DeviceRegistration]] = [:]
        var collectedTombstones: [String: Date] = [:]
        var collectedSeen: [String: Date] = [:]
        var cursor: ClusterSyncCursor? = nil
        var pages = 0
        repeat {
            let (resp, _) = pageStore.snapshotPage(cursor: cursor, limit: 37, now: baseDate.addingTimeInterval(200))
            pages += 1
            for (k, v) in resp.devicesByPubkey {
                #expect(collectedDevices[k] == nil)
                collectedDevices[k] = v
            }
            for (k, v) in resp.tombstones {
                #expect(collectedTombstones[k] == nil)
                collectedTombstones[k] = v
            }
            for (k, v) in resp.seenEventIDs {
                #expect(collectedSeen[k] == nil)
                collectedSeen[k] = v
            }
            cursor = resp.nextCursor
        } while cursor != nil

        let expectedFull = pageStore.snapshot(now: baseDate.addingTimeInterval(200))
        #expect(pages == 5) // ceil(180 / 37) == 5
        #expect(collectedDevices == expectedFull.devicesByPubkey)
        #expect(collectedTombstones == expectedFull.tombstones)
        #expect(collectedSeen == expectedFull.seenEventIDs)

        // Cache invalidation after mutation reflects newly added key accurately.
        let extraPK = String(format: "7%063x", 999)
        _ = pageStore.register(pubkeyHex: extraPK, device: makeDevice(String(format: "7%063x", 999), updatedAt: baseDate), now: baseDate)
        let (afterAddResp, _) = pageStore.snapshotPage(
            cursor: ClusterSyncCursor(afterPubkey: String(format: "7%063x", 998), pubkeysExhausted: false, tombstonesExhausted: true, seenEventsExhausted: true),
            limit: 10,
            includeTombstones: false,
            includeSeenEvents: false,
            now: baseDate
        )
        #expect(Array(afterAddResp.devicesByPubkey.keys) == [extraPK])

        // 2. RelayWatcher incremental chunk refresh replaces ONLY the dirty chunk & fast-paths no-op refreshes.
        let chunkStore = RegistrationStore(now: { baseDate })
        for i in 1...10 {
            _ = chunkStore.register(pubkeyHex: String(format: "%064x", i), device: makeDevice(String(format: "a%063x", i), updatedAt: baseDate), now: baseDate)
        }
        let topoGen = LockedValue<UInt64>(1)
        let watcher = RelayWatcher(
            relayURLs: [],
            store: chunkStore,
            apns: try makeTestAPNS(),
            ownedPubkeysFilter: { $0 },
            topologyGenerationProvider: { topoGen.value },
            maxPubkeysPerSubscription: 4,
            incrementalChunkRefresh: true,
            now: { baseDate }
        )
        watcher.start()
        defer { watcher.stop() }
        let sent = LockedList<String>()
        let relayKey = "wss://incremental.example"
        let initSubs = watcher.attachSimulatedRelayAll(key: relayKey) { sent.append($0) }
        #expect(initSubs == ["gw-sub-0", "gw-sub-1", "gw-sub-2"])
        for sub in initSubs {
            watcher.handleRelayMessage(#"["EOSE","\#(sub)"]"#, fromRelay: relayKey)
        }

        // Unchanged store & topology -> O(1) fast-path emits zero frames.
        let beforeNoOp = sent.snapshot.count
        watcher.refreshSubscriptionsIfNeeded()
        #expect(sent.snapshot.count == beforeNoOp)

        // Adding 11th pubkey dirties ONLY slot 2 (which has 2 < 4 keys) -> emits ONLY 1 REQ!
        let pk11 = String(format: "%064x", 11)
        _ = chunkStore.register(pubkeyHex: pk11, device: makeDevice(String(format: "a%063x", 11), updatedAt: baseDate), now: baseDate)
        let beforeInc = sent.snapshot.count
        watcher.refreshSubscriptionsIfNeeded()
        let incFrames = Array(sent.snapshot.dropFirst(beforeInc))
        #expect(incFrames.count == 1)
        #expect(incFrames[0].contains(#""gw-sub-3""#))
        #expect(incFrames[0].contains(pk11))

        // EOSE on gw-sub-3 closes ONLY gw-sub-2 (leaving gw-sub-0 and gw-sub-1 live untouched!).
        let beforeIncEOSE = sent.snapshot.count
        watcher.handleRelayMessage(#"["EOSE","gw-sub-3"]"#, fromRelay: relayKey)
        #expect(Array(sent.snapshot.dropFirst(beforeIncEOSE)) == [#"["CLOSE","gw-sub-2"]"#])

        // 3. Append-only WAL persists deltas with 0600 permissions, replays on reload, and compacts cleanly on unregister/flush.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-g7-wal-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let walURL = tempDir.appendingPathComponent("registrations.json.wal")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let walStore = RegistrationStore(persistenceURL: persistURL, persistDebounceInterval: 0.05, now: { baseDate })
        let wPK1 = String(format: "1%063x", 1)
        let wTok1 = String(format: "a%063x", 1)
        let wPK2 = String(format: "2%063x", 2)
        let wTok2 = String(format: "b%063x", 2)
        _ = walStore.register(pubkeyHex: wPK1, device: makeDevice(wTok1, updatedAt: baseDate), now: baseDate)
        walStore.flush()
        #expect(FileManager.default.fileExists(atPath: persistURL.path))
        #expect(!FileManager.default.fileExists(atPath: walURL.path))

        // Additive mutations after base snapshot write to `.wal` with 0600 permissions.
        _ = walStore.register(pubkeyHex: wPK2, device: makeDevice(wTok2, updatedAt: baseDate.addingTimeInterval(1)), now: baseDate.addingTimeInterval(1))
        walStore.markDelivered(eventID: "wal-evt-1", deviceToken: wTok2, now: baseDate.addingTimeInterval(1))
        try await waitUntil(timeout: 2.0) { walStore.diskWriteCount >= 2 }
        #expect(FileManager.default.fileExists(atPath: walURL.path))
        let walAttrs = try FileManager.default.attributesOfItem(atPath: walURL.path)
        let walPerms = try #require((walAttrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((walPerms & 0o777) == 0o600)

        // Reload without calling flush() replays `.wal` completely.
        let reloadedFromWAL = RegistrationStore(persistenceURL: persistURL, now: { baseDate.addingTimeInterval(2) })
        #expect(reloadedFromWAL.pubkeyCount == 2)
        #expect(reloadedFromWAL.hasDelivered(eventID: "wal-evt-1", deviceToken: wTok2, now: baseDate.addingTimeInterval(2)))
        #expect(reloadedFromWAL.syncDigests(now: baseDate.addingTimeInterval(2)) == walStore.syncDigests(now: baseDate.addingTimeInterval(2)))

        // Unregister forces full snapshot compaction and removes `.wal` so removed tokens never linger on disk.
        _ = walStore.unregister(pubkeyHex: wPK2, token: wTok2, now: baseDate.addingTimeInterval(3))
        walStore.flush()
        #expect(!FileManager.default.fileExists(atPath: walURL.path))
        let compactedText = try String(contentsOf: persistURL, encoding: .utf8)
        #expect(!compactedText.contains(wPK2))
        #expect(!compactedText.contains(wTok2))
    }

    @Test("A registration made while the first snapshot is written survives an unclean restart")
    func registrationDuringFirstSnapshotWriteIsPersisted() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-first-snapshot-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Enough state to make the first snapshot write take some milliseconds.
        var initial: [String: [DeviceRegistration]] = [:]
        for i in 0..<5_000 {
            initial[String(format: "1%063x", i)] = [makeDevice(String(format: "a%063x", i), updatedAt: baseDate)]
        }
        let store = RegistrationStore(persistenceURL: persistURL, persistDebounceInterval: 0.05, now: { baseDate })
        _ = store.merge(snapshot: RegistrationSnapshot(devicesByPubkey: initial), now: baseDate)
        #expect(!FileManager.default.fileExists(atPath: persistURL.path))

        // Register once per millisecond from before the first write until after it. Some
        // registrations then fall between the capture of the snapshot and its completion.
        let flushDone = LockedValue(false)
        DispatchQueue.global().async {
            store.flush()
            flushDone.value = true
        }
        var registered = 0
        func registerNext() {
            let pubkey = String(format: "2%063x", registered)
            _ = store.register(pubkeyHex: pubkey, device: makeDevice(String(format: "b%063x", registered), updatedAt: baseDate), now: baseDate)
            registered += 1
        }
        while !flushDone.value && registered < 5_000 {
            registerNext()
            try await Task.sleep(for: .milliseconds(1))
        }
        try await waitUntil(timeout: 10.0) { flushDone.value }
        #expect(flushDone.value)
        // The snapshot is on disk now, so this one goes to the WAL.
        registerNext()
        #expect(store.pubkeyCount == 5_000 + registered)

        // The debounced writes run. A write captured before the last registration can
        // still be in flight, so wait for the store to report nothing left to write, not
        // for a write count. Then the process "dies": no flush().
        try await waitUntil(timeout: 10.0) { store.hasWrittenAllChanges() }
        #expect(store.hasWrittenAllChanges())
        #expect(store.diskWriteCount >= 2)
        let reloaded = RegistrationStore(persistenceURL: persistURL, now: { baseDate })
        #expect(reloaded.pubkeyCount == 5_000 + registered)
    }

    @Test("G7: Corrupt or unterminated WAL tail is repaired before accepting further appends")
    func g7TruncatedWALRepairBeforeFurtherAppends() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-g7-wal-repair-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let walURL = tempDir.appendingPathComponent("registrations.json.wal")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pk1 = String(format: "1%063x", 1)
        let tok1 = String(format: "a%063x", 1)
        let pk2 = String(format: "2%063x", 2)
        let tok2 = String(format: "b%063x", 2)
        let pk3 = String(format: "3%063x", 3)
        let tok3 = String(format: "c%063x", 3)

        // 1. Seed base snapshot + 1 valid WAL record.
        let store1 = RegistrationStore(persistenceURL: persistURL, persistDebounceInterval: 0.02, now: { baseDate })
        _ = store1.register(pubkeyHex: pk1, device: makeDevice(tok1, updatedAt: baseDate), now: baseDate)
        store1.flush()
        _ = store1.register(pubkeyHex: pk2, device: makeDevice(tok2, updatedAt: baseDate.addingTimeInterval(1)), now: baseDate.addingTimeInterval(1))
        store1.markDelivered(eventID: "wal-valid-1", deviceToken: tok2, now: baseDate.addingTimeInterval(1))
        try await waitUntil(timeout: 2.0) { store1.diskWriteCount >= 2 }
        let validWALSize = try Data(contentsOf: walURL).count
        #expect(validWALSize > 0)

        // 2. Simulate a crash mid-write leaving a partial corrupt trailing WAL record.
        let corruptTail = Data(#"{"upsertDevice":{"pubkey":"deadbeef"#.utf8)
        let handle = try FileHandle(forWritingTo: walURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: corruptTail)
        try handle.close()
        #expect(try Data(contentsOf: walURL).count == validWALSize + corruptTail.count)

        // 3. Reloading truncates the WAL back to the last valid record boundary before accepting appends.
        let recovered = RegistrationStore(
            persistenceURL: persistURL,
            persistDebounceInterval: 0.02,
            now: { baseDate.addingTimeInterval(2) }
        )
        #expect(recovered.pubkeyCount == 2)
        #expect(recovered.hasDelivered(eventID: "wal-valid-1", deviceToken: tok2, now: baseDate.addingTimeInterval(2)))
        #expect(try Data(contentsOf: walURL).count == validWALSize)

        // 4. Subsequent append-only writes after recovery survive another unclean restart (no flush()).
        _ = recovered.register(
            pubkeyHex: pk3,
            device: makeDevice(tok3, updatedAt: baseDate.addingTimeInterval(3)),
            now: baseDate.addingTimeInterval(3)
        )
        recovered.markDelivered(eventID: "wal-post-repair", deviceToken: tok3, now: baseDate.addingTimeInterval(3))
        try await waitUntil(timeout: 2.0) { recovered.diskWriteCount >= 1 }
        #expect(FileManager.default.fileExists(atPath: walURL.path))

        let reloadedAfterAppend = RegistrationStore(
            persistenceURL: persistURL,
            now: { baseDate.addingTimeInterval(4) }
        )
        #expect(reloadedAfterAppend.pubkeyCount == 3)
        #expect(reloadedAfterAppend.hasDelivered(eventID: "wal-valid-1", deviceToken: tok2, now: baseDate.addingTimeInterval(4)))
        #expect(reloadedAfterAppend.hasDelivered(eventID: "wal-post-repair", deviceToken: tok3, now: baseDate.addingTimeInterval(4)))

        // 5. A valid final WAL line lacking its trailing newline forces full snapshot compaction before appends.
        var walBytes = try Data(contentsOf: walURL)
        if walBytes.last == 0x0A {
            walBytes.removeLast()
            try walBytes.write(to: walURL)
        }
        let unterminatedRecovered = RegistrationStore(
            persistenceURL: persistURL,
            persistDebounceInterval: 0.02,
            now: { baseDate.addingTimeInterval(5) }
        )
        try await waitUntil(timeout: 2.0) { unterminatedRecovered.diskWriteCount >= 1 }
        #expect(!FileManager.default.fileExists(atPath: walURL.path))
        let afterCompactReload = RegistrationStore(
            persistenceURL: persistURL,
            now: { baseDate.addingTimeInterval(6) }
        )
        #expect(afterCompactReload.pubkeyCount == 3)
        #expect(afterCompactReload.hasDelivered(eventID: "wal-post-repair", deviceToken: tok3, now: baseDate.addingTimeInterval(6)))
    }

    @Test("A corrupt WAL line between valid records is skipped, and the later records are kept and compacted")
    func corruptMiddleWALLineKeepsLaterRecords() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-wal-middle-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let walURL = tempDir.appendingPathComponent("registrations.json.wal")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pk1 = String(format: "1%063x", 1)
        let tok1 = String(format: "a%063x", 1)
        let pk2 = String(format: "2%063x", 2)
        let tok2 = String(format: "b%063x", 2)
        let pk3 = String(format: "3%063x", 3)
        let tok3 = String(format: "c%063x", 3)

        // 1. Base snapshot, then one valid WAL batch.
        let store1 = RegistrationStore(persistenceURL: persistURL, persistDebounceInterval: 0.02, now: { baseDate })
        _ = store1.register(pubkeyHex: pk1, device: makeDevice(tok1, updatedAt: baseDate), now: baseDate)
        store1.flush()
        _ = store1.register(pubkeyHex: pk2, device: makeDevice(tok2, updatedAt: baseDate.addingTimeInterval(1)), now: baseDate.addingTimeInterval(1))
        store1.markDelivered(eventID: "wal-before-bad", deviceToken: tok2, now: baseDate.addingTimeInterval(1))
        try await waitUntil(timeout: 2.0) { store1.diskWriteCount >= 2 }

        // 2. A bad line, then a second valid batch after it.
        let handle = try FileHandle(forWritingTo: walURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"upsertDevice":{"pubkey":"deadbeef"# + "\n").utf8))
        try handle.close()
        _ = store1.register(pubkeyHex: pk3, device: makeDevice(tok3, updatedAt: baseDate.addingTimeInterval(2)), now: baseDate.addingTimeInterval(2))
        store1.markDelivered(eventID: "wal-after-bad", deviceToken: tok3, now: baseDate.addingTimeInterval(2))
        try await waitUntil(timeout: 2.0) { store1.diskWriteCount >= 3 }
        let walLines = try String(contentsOf: walURL, encoding: .utf8).split(separator: "\n")
        #expect(walLines.count == 5)
        #expect(walLines.dropFirst(2).first == #"{"upsertDevice":{"pubkey":"deadbeef"#)

        // 3. Reloading keeps the records on both sides of the bad line.
        let recovered = RegistrationStore(
            persistenceURL: persistURL,
            persistDebounceInterval: 0.02,
            now: { baseDate.addingTimeInterval(3) }
        )
        #expect(recovered.pubkeyCount == 3)
        #expect(recovered.hasDelivered(eventID: "wal-before-bad", deviceToken: tok2, now: baseDate.addingTimeInterval(3)))
        #expect(recovered.hasDelivered(eventID: "wal-after-bad", deviceToken: tok3, now: baseDate.addingTimeInterval(3)))

        // 4. A full snapshot replaces the WAL, so the bad line does not stay on disk.
        try await waitUntil(timeout: 2.0) { recovered.diskWriteCount >= 1 }
        #expect(!FileManager.default.fileExists(atPath: walURL.path))
        let afterCompactReload = RegistrationStore(
            persistenceURL: persistURL,
            now: { baseDate.addingTimeInterval(4) }
        )
        #expect(afterCompactReload.pubkeyCount == 3)
        #expect(afterCompactReload.hasDelivered(eventID: "wal-after-bad", deviceToken: tok3, now: baseDate.addingTimeInterval(4)))
    }

    @Test("Corrupt WAL lines with no valid record after them are still truncated as a torn tail")
    func corruptTrailingWALLinesAreTruncated() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-gateway-wal-tail-\(UUID().uuidString)", isDirectory: true)
        let persistURL = tempDir.appendingPathComponent("registrations.json")
        let walURL = tempDir.appendingPathComponent("registrations.json.wal")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pk1 = String(format: "1%063x", 1)
        let tok1 = String(format: "a%063x", 1)
        let pk2 = String(format: "2%063x", 2)
        let tok2 = String(format: "b%063x", 2)

        let store1 = RegistrationStore(persistenceURL: persistURL, persistDebounceInterval: 0.02, now: { baseDate })
        _ = store1.register(pubkeyHex: pk1, device: makeDevice(tok1, updatedAt: baseDate), now: baseDate)
        store1.flush()
        _ = store1.register(pubkeyHex: pk2, device: makeDevice(tok2, updatedAt: baseDate.addingTimeInterval(1)), now: baseDate.addingTimeInterval(1))
        try await waitUntil(timeout: 2.0) { store1.diskWriteCount >= 2 }
        let validWALSize = try Data(contentsOf: walURL).count
        #expect(validWALSize > 0)

        // A bad line, an empty line, and a second bad line without a newline.
        let handle = try FileHandle(forWritingTo: walURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((#"{"upsertDevice":{"pubkey":"deadbeef"# + "\n\n" + #"{"seenEvent":{"key""#).utf8))
        try handle.close()

        let recovered = RegistrationStore(
            persistenceURL: persistURL,
            persistDebounceInterval: 0.02,
            now: { baseDate.addingTimeInterval(2) }
        )
        #expect(recovered.pubkeyCount == 2)
        // The WAL is cut back to the last valid record. No full snapshot replaces it.
        #expect(try Data(contentsOf: walURL).count == validWALSize)
        try await Task.sleep(for: .milliseconds(200))
        #expect(recovered.diskWriteCount == 0)
        #expect(try Data(contentsOf: walURL).count == validWALSize)
    }
}
