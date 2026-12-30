//
// SignedRequestAdmissionTests.swift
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

/// What a request without a valid signature can use up on `/v1/*`, and what it cannot.
struct SignedRequestAdmissionTests {
    private static let origin = "https://push.bitchat.free"
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    private struct Client {
        let key: BitSecp256k1.SchnorrPrivateKey
        let token: String

        var pubkeyHex: String {
            key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }

        var value: Int { lock.withLock { count } }
    }

    /// Runs each request on a thread of its own. A request that a test holds then keeps
    /// no other request from running, however few threads the shared pool has.
    private final class ThreadPerRequest: TaskExecutor {
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            Thread { job.runSynchronously(on: self.asUnownedTaskExecutor()) }.start()
        }
    }

    private func makeClient(_ index: Int) throws -> Client {
        Client(
            key: try BitSecp256k1.SchnorrPrivateKey(),
            token: String(repeating: "a", count: 48) + String(format: "%016x", index)
        )
    }

    private func makeRouter(
        store: RegistrationStore,
        perAddressPerMinute: Int = 60,
        sharedPerMinute: Int = 1_200,
        perKeyPerMinute: Int = 30,
        newPubkeyPerIPPerHour: Int = 20,
        newPubkeyGlobalPerHour: Int = 600,
        maxRateBuckets: Int = PushGatewayRouter.defaultMaxRateBuckets,
        onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)? = nil
    ) throws -> PushGatewayRouter {
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation
            ),
            sendRequest: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            }
        )
        return PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: [Self.origin],
            trustFlyClientIP: true,
            maxRequestsPerMinutePerPubkey: perKeyPerMinute,
            preAuthPerIPRatePerMinute: perAddressPerMinute,
            preAuthGlobalRatePerMinute: sharedPerMinute,
            newPubkeyPerIPRatePerHour: newPubkeyPerIPPerHour,
            newPubkeyGlobalRatePerHour: newPubkeyGlobalPerHour,
            maxRateBuckets: maxRateBuckets,
            onUnregisterReplicated: onUnregisterReplicated
        )
    }

    /// A NIP-98 header for `client`. `signedBy` signs with another key, which gives a
    /// well-formed event whose signature does not verify. `secondsAfterNow` moves the time
    /// of the event, which gives another event for the same request.
    private func authorization(
        for client: Client,
        path: String,
        body: Data,
        signedBy signer: BitSecp256k1.SchnorrPrivateKey? = nil,
        secondsAfterNow: Int = 0
    ) throws -> String {
        let hashHex = Data(SHA256.hash(data: body)).map { String(format: "%02x", $0) }.joined()
        let tags: [[String]] = [["u", Self.origin + path], ["method", "POST"], ["payload", hashHex]]
        let createdAt = Int(Self.now.timeIntervalSince1970) + secondsAfterNow
        let serialized: [Any] = [0, client.pubkeyHex, createdAt, 27235, tags, ""]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let signature = try (signer ?? client.key).sign(
            message: Array(digest),
            auxiliaryRand: [UInt8](repeating: 7, count: 32)
        )
        let event: [String: Any] = [
            "id": digest.map { String(format: "%02x", $0) }.joined(),
            "pubkey": client.pubkeyHex,
            "created_at": createdAt,
            "kind": 27235,
            "tags": tags,
            "content": "",
            "sig": signature.map { String(format: "%02x", $0) }.joined()
        ]
        let eventData = try JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes])
        return "Nostr " + eventData.base64EncodedString()
    }

    private func registerRequest(
        _ client: Client,
        from address: String,
        signedBy signer: BitSecp256k1.SchnorrPrivateKey? = nil
    ) throws -> HTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: [
            "platform": "ios",
            "token": client.token,
            "pubkey": client.pubkeyHex,
            "bundle_id": "chat.bitchat",
            "sandbox": true,
            "silent_only": false
        ])
        let header = try authorization(for: client, path: "/v1/register", body: body, signedBy: signer)
        return HTTPRequest(
            method: "POST",
            path: "/v1/register",
            headers: ["fly-client-ip": address, "authorization": header],
            body: body
        )
    }

    /// `bodyPubkey` puts another key in the body than the one that signs.
    private func unregisterRequest(
        _ client: Client,
        from address: String,
        bodyPubkey: String? = nil,
        secondsAfterNow: Int = 0
    ) throws -> HTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: [
            "token": client.token,
            "pubkey": bodyPubkey ?? client.pubkeyHex
        ])
        let header = try authorization(
            for: client,
            path: "/v1/unregister",
            body: body,
            secondsAfterNow: secondsAfterNow
        )
        return HTTPRequest(
            method: "POST",
            path: "/v1/unregister",
            headers: ["fly-client-ip": address, "authorization": header],
            body: body
        )
    }

    private func unsignedRequest(from address: String) -> HTTPRequest {
        HTTPRequest(method: "POST", path: "/v1/unregister", headers: ["fly-client-ip": address], body: Data())
    }

    @Test("Requests without a signature leave room for signed requests")
    func requestsWithoutSignatureLeaveRoomForSignedRequests() async throws {
        let store = RegistrationStore(now: { Self.now })
        // The default limits: 60 a minute for one address, 1,200 a minute for all signed requests.
        let router = try makeRouter(store: store)

        var statuses: [Int: Int] = [:]
        for address in 0..<24 {
            for _ in 0..<50 {
                let response = await router.handle(unsignedRequest(from: "203.0.113.\(address + 1)"), now: Self.now)
                statuses[response.statusCode, default: 0] += 1
            }
        }
        #expect(statuses == [401: 1_200])

        let client = try makeClient(1)
        let registered = await router.handle(try registerRequest(client, from: "198.51.100.77"), now: Self.now)
        #expect(registered.statusCode == 200)
        #expect(store.pubkeyCount == 1)

        let unregistered = await router.handle(try unregisterRequest(client, from: "198.51.100.77"), now: Self.now)
        #expect(unregistered.statusCode == 200)
        #expect(store.pubkeyCount == 0)
    }

    @Test("Forged and replayed signatures do not use the budget of signed requests")
    func forgedAndReplayedSignaturesDoNotUseSignedBudget() async throws {
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, perAddressPerMinute: 10, sharedPerMinute: 2)
        let first = try makeClient(1)
        let second = try makeClient(2)
        let third = try makeClient(3)

        let firstRequest = try registerRequest(first, from: "198.51.100.1")
        #expect((await router.handle(firstRequest, now: Self.now)).statusCode == 200)

        // The same signed request again, sent from other addresses.
        for address in 2...4 {
            let replay = HTTPRequest(
                method: firstRequest.method,
                path: firstRequest.path,
                headers: firstRequest.headers.merging(["fly-client-ip": "198.51.100.\(address)"]) { _, new in new },
                body: firstRequest.body
            )
            #expect((await router.handle(replay, now: Self.now)).statusCode == 401)
        }

        // Well-formed events for someone else's key, signed with the wrong key.
        let forger = try BitSecp256k1.SchnorrPrivateKey()
        for address in 5...7 {
            let forged = try registerRequest(second, from: "198.51.100.\(address)", signedBy: forger)
            #expect((await router.handle(forged, now: Self.now)).statusCode == 401)
        }
        #expect(store.pubkeyCount == 1)

        // The second signed request still fits, and the third shows the budget is still enforced.
        #expect((await router.handle(try registerRequest(second, from: "198.51.100.8"), now: Self.now)).statusCode == 200)
        #expect((await router.handle(try registerRequest(third, from: "198.51.100.9"), now: Self.now)).statusCode == 429)
        #expect(store.pubkeyCount == 2)
    }

    @Test("Removing a held registration does not wait on the budget of signed requests")
    func removingHeldRegistrationDoesNotWaitOnSignedBudget() async throws {
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, perAddressPerMinute: 10, sharedPerMinute: 1)
        let registered = try makeClient(1)
        let stranger = try makeClient(2)

        #expect((await router.handle(try registerRequest(registered, from: "198.51.100.1"), now: Self.now)).statusCode == 200)
        // Signed requests have now used the whole shared budget.
        #expect((await router.handle(try registerRequest(stranger, from: "198.51.100.2"), now: Self.now)).statusCode == 429)

        let removed = await router.handle(try unregisterRequest(registered, from: "198.51.100.1"), now: Self.now)
        #expect(removed.statusCode == 200)
        #expect(store.pubkeyCount == 0)

        // An unregister for a pair the gateway does not hold only records a tombstone and
        // tells the other machines, so it still counts against the shared budget.
        let unknown = await router.handle(try unregisterRequest(stranger, from: "198.51.100.2"), now: Self.now)
        #expect(unknown.statusCode == 429)
    }

    @Test("Refused requests take no place in the replay cache")
    func refusedRequestsTakeNoPlaceInReplayCache() async throws {
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, sharedPerMinute: 1)
        let admitted = try registerRequest(makeClient(0), from: "198.51.100.1")
        #expect((await router.handle(admitted, now: Self.now)).statusCode == 200)

        let refused = try (1...5).map { try registerRequest(makeClient($0), from: "203.0.113.\($0)") }
        for request in refused {
            #expect((await router.handle(request, now: Self.now)).statusCode == 429)
        }
        #expect(router.seenNIP98EventIDs.count == 1)

        // A refused request can be sent again when the budget allows it, an admitted one cannot.
        let later = Self.now.addingTimeInterval(60)
        #expect((await router.handle(admitted, now: later)).statusCode == 401)
        #expect((await router.handle(refused[0], now: later)).statusCode == 200)
    }

    @Test("Keys refused by the shared budget take no place in the table of keys")
    func keysRefusedBySharedBudgetTakeNoPlaceInKeyTable() async throws {
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, sharedPerMinute: 2, perKeyPerMinute: 1, maxRateBuckets: 3)
        for (index, status) in [200, 200, 429].enumerated() {
            let request = try registerRequest(makeClient(index), from: "203.0.113.\(index + 1)")
            #expect((await router.handle(request, now: Self.now)).statusCode == status)
        }

        // One shared token is back after 30 seconds, and the third place is still free.
        let request = try registerRequest(makeClient(3), from: "198.51.100.1")
        #expect((await router.handle(request, now: Self.now.addingTimeInterval(30))).statusCode == 200)
    }

    @Test("Removing a held registration works while the table of keys is full")
    func removingHeldRegistrationWorksWhileKeyTableIsFull() async throws {
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, perKeyPerMinute: 1, maxRateBuckets: 1)
        let registered = try makeClient(1)
        // The registration takes the only place.
        #expect((await router.handle(try registerRequest(registered, from: "198.51.100.1"), now: Self.now)).statusCode == 200)

        // Neither a pair the gateway does not hold nor another key in the body skips the limits.
        let unknown = try unregisterRequest(makeClient(2), from: "198.51.100.2")
        #expect((await router.handle(unknown, now: Self.now)).statusCode == 429)
        let mismatched = try unregisterRequest(registered, from: "198.51.100.1", bodyPubkey: makeClient(3).pubkeyHex)
        #expect((await router.handle(mismatched, now: Self.now)).statusCode == 429)
        #expect(store.pubkeyCount == 1)

        let removal = try unregisterRequest(registered, from: "198.51.100.1")
        #expect((await router.handle(removal, now: Self.now)).statusCode == 200)
        #expect(store.pubkeyCount == 0)
        #expect((await router.handle(removal, now: Self.now)).statusCode == 401)
    }

    @Test("Of many unregisters for one held registration only the one that removes it skips the limits")
    func onlyTheUnregisterThatRemovesSkipsTheLimits() async throws {
        let store = RegistrationStore(now: { Self.now })
        let replications = Counter()
        // The registration takes one of the three shared tokens, so two are left.
        let router = try makeRouter(
            store: store,
            sharedPerMinute: 3,
            onUnregisterReplicated: { _, _, _ in replications.increment() }
        )
        let owner = try makeClient(1)
        #expect((await router.handle(try registerRequest(owner, from: "198.51.100.1"), now: Self.now)).statusCode == 200)

        // The first request that is let past the limits stops until every other request
        // has its answer. So the others arrive before the first one is done.
        let unmetered = Counter()
        let othersAnswered = DispatchSemaphore(value: 0)
        router.unmeteredUnregisterForTesting = {
            if unmetered.increment() == 1 {
                othersAnswered.wait()
            }
        }

        // Sixteen requests for the same pair, each with an event and an address of its own.
        let requests = try (0..<16).map {
            try unregisterRequest(owner, from: "203.0.113.\($0 + 1)", secondsAfterNow: $0)
        }
        let threads = ThreadPerRequest()
        var statuses: [Int: Int] = [:]
        await withTaskGroup(of: Int.self) { group in
            for request in requests {
                group.addTask(executorPreference: threads) {
                    await router.handle(request, now: Self.now).statusCode
                }
            }
            var answered = 0
            for await status in group {
                statuses[status, default: 0] += 1
                answered += 1
                if answered == requests.count - 1 {
                    othersAnswered.signal()
                }
            }
        }

        // One request removed the registration and was not charged. The others were charged
        // like an unregister for a pair the gateway does not hold: two took the two shared
        // tokens, and the rest were refused before they left anything behind.
        #expect(unmetered.value == 1)
        #expect(statuses == [200: 3, 429: requests.count - 3])
        #expect(store.pubkeyCount == 0)
        // Only an admitted request tells the other machines, and only its ID is kept:
        // the registration, the removal and the two charged requests.
        #expect(replications.value == 3)
        #expect(router.seenNIP98EventIDs.count == 4)

        // A later request for the same pair has nothing to remove either.
        let later = try unregisterRequest(owner, from: "198.51.100.1", secondsAfterNow: requests.count)
        #expect((await router.handle(later, now: Self.now)).statusCode == 429)
        #expect(unmetered.value == 1)
        #expect(replications.value == 3)
    }

    @Test("A refused unregister for a pair the gateway does not hold leaves no tombstone")
    func refusedUnregisterLeavesNoTombstone() async throws {
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, sharedPerMinute: 1)
        // The registration uses up the shared budget.
        #expect((await router.handle(try registerRequest(makeClient(1), from: "198.51.100.1"), now: Self.now)).statusCode == 200)

        let unknown = try unregisterRequest(makeClient(2), from: "198.51.100.2")
        #expect((await router.handle(unknown, now: Self.now)).statusCode == 429)
        #expect(store.snapshot(now: Self.now).tombstones.isEmpty)
    }

    @Test("An accepted request is not accepted again however many removals follow it")
    func acceptedRequestIsNotAcceptedAgainAfterManyRemovals() async throws {
        let store = RegistrationStore(now: { Self.now })
        // The default limits: 60 a minute for one address, 1,200 a minute for all signed requests.
        let router = try makeRouter(store: store)

        // The owner registers a token and removes it again.
        let owner = try makeClient(0)
        let registration = try registerRequest(owner, from: "198.51.100.1")
        let removal = try unregisterRequest(owner, from: "198.51.100.1")
        #expect((await router.handle(registration, now: Self.now)).statusCode == 200)
        #expect((await router.handle(removal, now: Self.now)).statusCode == 200)
        #expect(store.pubkeyCount == 0)

        // Someone holds 19,200 registrations, twice what the shared budget lets through
        // in the seven minutes the gateway keeps the ID of an accepted request.
        let holders = try (0..<2_400).map { _ in try BitSecp256k1.SchnorrPrivateKey() }
        let held = holders.enumerated().flatMap { keyIndex, key in
            (0..<8).map { tokenIndex in
                Client(key: key, token: String(repeating: "b", count: 48) + String(format: "%016x", keyIndex * 8 + tokenIndex))
            }
        }
        var devicesByPubkey: [String: [DeviceRegistration]] = [:]
        for client in held {
            devicesByPubkey[client.pubkeyHex, default: []].append(DeviceRegistration(
                token: client.token,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: true,
                silentOnly: false,
                updatedAt: Self.now
            ))
        }
        store.merge(snapshot: RegistrationSnapshot(devicesByPubkey: devicesByPubkey), now: Self.now)
        #expect(store.pubkeyCount == holders.count)

        // A minute later all of them are removed, 60 from each /64.
        let minuteLater = Self.now.addingTimeInterval(60)
        var statuses: [Int: Int] = [:]
        for (index, client) in held.enumerated() {
            let request = try unregisterRequest(client, from: "2001:db8:\(String(index / 60, radix: 16))::1")
            statuses[(await router.handle(request, now: minuteLater)).statusCode, default: 0] += 1
        }
        #expect(statuses == [200: held.count])
        #expect(store.pubkeyCount == 0)

        // Both of the owner's requests could still pass the time check, so neither may
        // work a second time: the registration would bring back the token the owner removed.
        let twoMinutesLater = Self.now.addingTimeInterval(120)
        #expect((await router.handle(removal, now: twoMinutesLater)).statusCode == 401)
        #expect((await router.handle(registration, now: twoMinutesLater)).statusCode == 401)
        #expect(store.pubkeyCount == 0)
    }

    @Test("The replay cache lets an ID go only when its event is too old to be sent again")
    func replayCacheLetsOnlyExpiredIDsGo() throws {
        let router = try makeRouter(store: RegistrationStore(now: { Self.now }))
        // The removal of a held registration passes no limit, so nothing but the number of
        // such removals bounds how many IDs arrive at once.
        func refusalOfRemoval(_ eventID: String, at time: Date) -> HTTPResponse? {
            router.refusalOfSignedRequest(eventID: eventID, keyLimit: ("unreg:owner", 1), now: time, unmeteredIf: { true })
        }
        let count = PushGatewayRouter.nip98PruneThreshold * 3
        let refused = (0..<count).filter { refusalOfRemoval("removal-\($0)", at: Self.now) != nil }
        #expect(refused.isEmpty)
        #expect(router.seenNIP98EventIDs.count == count)

        // Up to the end of the time the gateway keeps an ID, all of them stay.
        let lastMoment = Self.now.addingTimeInterval(PushGatewayRouter.nip98ReplayTTLSeconds)
        #expect(refusalOfRemoval("at-the-last-moment", at: lastMoment) == nil)
        #expect(router.seenNIP98EventIDs.count == count + 1)
        #expect(refusalOfRemoval("removal-0", at: lastMoment)?.statusCode == 401)

        // After that the next accepted request gives their room back.
        let afterwards = lastMoment.addingTimeInterval(PushGatewayRouter.nip98PruneMinIntervalSeconds)
        #expect(refusalOfRemoval("afterwards", at: afterwards) == nil)
        #expect(Set(router.seenNIP98EventIDs.keys) == ["at-the-last-moment", "afterwards"])
    }

    @Test("Addresses of one IPv6 /64 share a rate-limit bucket")
    func addressesOfOneIPv6PrefixShareBucket() async throws {
        let router = try makeRouter(store: RegistrationStore(now: { Self.now }), perAddressPerMinute: 2)

        func status(from address: String) async -> Int {
            await router.handle(unsignedRequest(from: address), now: Self.now).statusCode
        }

        #expect(await status(from: "2001:db8:1:2::1") == 401)
        #expect(await status(from: "2001:DB8:1:2:0:0:0:2") == 401)
        #expect(await status(from: "2001:db8:1:2:ffff:ffff:ffff:ffff") == 429)
        // The neighbouring /64 has its own bucket.
        #expect(await status(from: "2001:db8:1:3::1") == 401)

        // An IPv4 address counts as itself, however an IPv4-mapped form spells it.
        #expect(await status(from: "203.0.113.5") == 401)
        #expect(await status(from: "::ffff:203.0.113.5") == 401)
        #expect(await status(from: "0:0:0:0:0:ffff:cb00:7105") == 429)
        #expect(await status(from: "203.0.113.6") == 401)
    }

    @Test("Throwaway /v1/unregister flood hits hourly unmatched quota without starving /v1/register")
    func throwawayUnregisterFloodIsCappedWithoutStarvingRegister() async throws {
        let store = RegistrationStore(now: { Self.now })
        let replications = Counter()
        let router = try makeRouter(
            store: store,
            perAddressPerMinute: 60,
            sharedPerMinute: 100,
            newPubkeyPerIPPerHour: 2,
            newPubkeyGlobalPerHour: 5,
            onUnregisterReplicated: { _, _, _ in replications.increment() }
        )

        // 20 distinct IPs spray throwaway pubkeys to /v1/unregister: capped at global hourly quota (5),
        // never consuming the remaining 95 tokens of `signedGlobalBucket`.
        var admitted = 0
        var refused = 0
        for i in 0..<20 {
            let stranger = try makeClient(100 + i)
            let req = try unregisterRequest(stranger, from: "198.51.100.\(i + 1)")
            let resp = await router.handle(req, now: Self.now)
            if resp.statusCode == 200 {
                admitted += 1
            } else {
                #expect(resp.statusCode == 429)
                refused += 1
            }
        }
        #expect(admitted == 5)
        #expect(refused == 15)
        #expect(replications.value == 5)

        // Legitimate /v1/register still succeeds because `signedGlobalBucket` was NOT drained.
        let legit = try makeClient(999)
        let regResp = await router.handle(try registerRequest(legit, from: "203.0.113.99"), now: Self.now)
        #expect(regResp.statusCode == 200)
    }

    @Test("ClusterCoordinator bounded replication queue sheds excess bursts and serializes peer mutations without eviction")
    func clusterCoordinatorBoundedReplicationQueueSerializesWithoutEviction() async throws {
        let store = RegistrationStore(now: { Self.now })
        let peerA = ClusterPeer(nodeID: "fdaa:0:90::1", baseURL: URL(string: "http://[fdaa:0:90::1]:8788")!)
        let peerB = ClusterPeer(nodeID: "fdaa:0:90::2", baseURL: URL(string: "http://[fdaa:0:90::2]:8788")!)
        final class ConcurrencyTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var active = 0
            private var maxActive = 0
            private var total = 0

            func enter() {
                lock.withLock {
                    active += 1
                    if active > maxActive { maxActive = active }
                }
            }

            func leave() {
                lock.withLock {
                    active -= 1
                    total += 1
                }
            }

            var snapshot: (peak: Int, delivered: Int) {
                lock.withLock { (maxActive, total) }
            }
        }
        let tracker = ConcurrencyTracker()

        let coord = ClusterCoordinator(
            config: ClusterConfiguration(
                selfPeer: peerA,
                authToken: "queue-secret",
                syncIntervalSeconds: 60,
                maxConsecutiveFailures: 3,
                peerDiscovery: { [peerA, peerB] }
            ),
            store: store,
            sendRequest: { req in
                if req.url?.path == "/internal/sync" {
                    let ack = ClusterSyncResponse(digests: store.syncDigests())
                    return (try JSONEncoder().encode(ack), 200)
                }
                tracker.enter()
                try await Task.sleep(nanoseconds: 1_000_000)
                tracker.leave()
                return (Data(#"{"ok":true}"#.utf8), 200)
            }
        )
        defer { coord.stop() }
        await coord.refreshDiscoveryAndSync(syncAllPeers: true)
        #expect(coord.peerCount == 2)

        // Enqueue 400 rapid unregisters (> maxQueuedReplications = 256).
        let token = String(repeating: "a", count: 64)
        for i in 0..<400 {
            coord.enqueueUnregisterReplication(
                pubkeyHex: String(format: "%064x", i + 1),
                token: token,
                deletedAt: Self.now
            )
            #expect(coord.pendingReplicationCount <= ClusterCoordinator.maxQueuedReplications)
        }

        // Wait for queue to drain cleanly.
        let deadline = Date().addingTimeInterval(5.0)
        while coord.pendingReplicationCount > 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 30_000_000)

        let result = tracker.snapshot
        #expect(result.peak == 1)
        #expect(result.delivered > 0)
        #expect(result.delivered <= ClusterCoordinator.maxQueuedReplications + 10)
        #expect(coord.peerCount == 2)
    }
}
