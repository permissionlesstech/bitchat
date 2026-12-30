//
// DeviceTokenCheckTests.swift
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

/// A registration is stored only if APNs does not reject its device token.
struct DeviceTokenCheckTests {
    private static let origin = "https://push.bitchat.free"
    private static let now = Date(timeIntervalSince1970: 1_750_000_000)

    /// Stands in for APNs: it accepts the tokens it issued and rejects every other one.
    private final class FakeAPNs: @unchecked Sendable {
        enum Outage {
            /// A status that says nothing about the token.
            case status(Int)
            case noAnswer
        }

        private let lock = NSLock()
        private var issuedTokens: Set<String> = []
        private var outage: Outage?
        private var received: [URLRequest] = []
        private var duringCheck: (@Sendable () async -> Void)?

        func issueToken(_ index: Int) -> String {
            let token = String(repeating: "a", count: 48) + String(format: "%016x", index)
            lock.withLock { _ = issuedTokens.insert(token) }
            return token
        }

        func revoke(_ token: String) {
            lock.withLock { _ = issuedTokens.remove(token) }
        }

        func begin(_ outage: Outage) {
            lock.withLock { self.outage = outage }
        }

        /// Runs once, while the gateway waits for the next answer.
        func duringNextCheck(_ action: @escaping @Sendable () async -> Void) {
            lock.withLock { duringCheck = action }
        }

        func waitForAnswer() async {
            let action = lock.withLock {
                defer { duringCheck = nil }
                return duringCheck
            }
            await action?()
        }

        var requests: [URLRequest] {
            lock.withLock { received }
        }

        func respond(to request: URLRequest) throws -> (Data, HTTPURLResponse) {
            guard let url = request.url else { throw URLError(.badURL) }
            let state: (outage: Outage?, isIssued: Bool) = lock.withLock {
                received.append(request)
                return (outage, issuedTokens.contains(url.lastPathComponent))
            }
            let status: Int
            let reason: String?
            switch state {
            case (.noAnswer?, _):
                throw URLError(.cannotConnectToHost)
            case (.status(let code)?, _):
                status = code
                reason = "ServiceUnavailable"
            case (nil, true):
                status = 200
                reason = nil
            case (nil, false):
                status = 400
                reason = "BadDeviceToken"
            }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (reason.map { Data(#"{"reason":"\#($0)"}"#.utf8) } ?? Data(), response)
        }
    }

    private final class Recorder<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Value] = []
        func append(_ value: Value) { lock.withLock { stored.append(value) } }
        var values: [Value] { lock.withLock { stored } }
    }

    private struct Client {
        let key: BitSecp256k1.SchnorrPrivateKey

        init() throws {
            key = try BitSecp256k1.SchnorrPrivateKey()
        }

        var pubkeyHex: String {
            key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// A token APNs never issued. A client can make up any number of these.
    private func madeUpToken(_ index: Int) -> String {
        String(repeating: "b", count: 48) + String(format: "%016x", index)
    }

    private func makeRouter(
        store: RegistrationStore,
        apns fakeAPNs: FakeAPNs,
        newPubkeyPerIPRatePerHour: Int = 20,
        newPubkeyGlobalRatePerHour: Int = 600,
        onSubscriptionsChanged: @escaping @Sendable () -> Void = {},
        onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)? = nil,
        verifyDeviceTokenWithAPNs: Bool = true
    ) throws -> PushGatewayRouter {
        let apns = try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: P256.Signing.PrivateKey().pemRepresentation
            ),
            sendRequest: { request in
                await fakeAPNs.waitForAnswer()
                return try fakeAPNs.respond(to: request)
            }
        )
        return PushGatewayRouter(
            store: store,
            apns: apns,
            allowedOrigins: [Self.origin],
            onSubscriptionsChanged: onSubscriptionsChanged,
            trustFlyClientIP: true,
            newPubkeyPerIPRatePerHour: newPubkeyPerIPRatePerHour,
            newPubkeyGlobalRatePerHour: newPubkeyGlobalRatePerHour,
            onUnregisterReplicated: onUnregisterReplicated,
            verifyDeviceTokenWithAPNs: verifyDeviceTokenWithAPNs
        )
    }

    /// `sequence` keeps two requests with the same body from being one NIP-98 event.
    private func signedRequest(
        _ path: String,
        body: [String: Any],
        client: Client,
        from address: String,
        sequence: Int = 0
    ) throws -> HTTPRequest {
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let hashHex = Data(SHA256.hash(data: bodyData)).map { String(format: "%02x", $0) }.joined()
        let tags: [[String]] = [["u", Self.origin + path], ["method", "POST"], ["payload", hashHex]]
        let createdAt = Int(Self.now.timeIntervalSince1970) + sequence
        let serialized: [Any] = [0, client.pubkeyHex, createdAt, 27235, tags, ""]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let signature = try client.key.sign(message: Array(digest), auxiliaryRand: [UInt8](repeating: 7, count: 32))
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
        return HTTPRequest(
            method: "POST",
            path: path,
            headers: ["fly-client-ip": address, "authorization": "Nostr " + eventData.base64EncodedString()],
            body: bodyData
        )
    }

    private func register(
        _ client: Client,
        token: String,
        from address: String,
        on router: PushGatewayRouter,
        sequence: Int = 0
    ) async throws -> Int {
        let body: [String: Any] = [
            "platform": "ios",
            "token": token,
            "pubkey": client.pubkeyHex,
            "bundle_id": "chat.bitchat",
            "sandbox": false,
            "silent_only": false
        ]
        let request = try signedRequest("/v1/register", body: body, client: client, from: address, sequence: sequence)
        return await router.handle(request, now: Self.now).statusCode
    }

    private func unregister(
        _ client: Client,
        token: String,
        from address: String,
        on router: PushGatewayRouter
    ) async throws -> Int {
        let body: [String: Any] = ["token": token, "pubkey": client.pubkeyHex]
        let request = try signedRequest("/v1/unregister", body: body, client: client, from: address)
        return await router.handle(request, now: Self.now).statusCode
    }

    @Test("Made-up device tokens do not take the places of real devices")
    func madeUpTokensDoNotTakePlacesOfRealDevices() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(maxPubkeys: 3, now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)

        for index in 0..<3 {
            let status = try await register(Client(), token: madeUpToken(index), from: "203.0.113.\(index + 1)", on: router)
            #expect(status == 400)
        }
        #expect(store.pubkeyCount == 0)

        let status = try await register(Client(), token: apns.issueToken(1), from: "198.51.100.77", on: router)
        #expect(status == 200)
        #expect(store.pubkeyCount == 1)
    }

    @Test("Made-up device tokens do not use up the hourly budget for new public keys")
    func madeUpTokensDoNotUseUpHourlyBudget() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns, newPubkeyPerIPRatePerHour: 10, newPubkeyGlobalRatePerHour: 2)

        for index in 0..<5 {
            let status = try await register(Client(), token: madeUpToken(index), from: "203.0.113.\(index + 1)", on: router)
            #expect(status == 400)
        }

        // Both places of the hour are still free, and the limit still holds for real devices.
        #expect(try await register(Client(), token: apns.issueToken(1), from: "198.51.100.1", on: router) == 200)
        #expect(try await register(Client(), token: apns.issueToken(2), from: "198.51.100.2", on: router) == 200)
        #expect(try await register(Client(), token: apns.issueToken(3), from: "198.51.100.3", on: router) == 429)
        #expect(store.pubkeyCount == 2)
    }

    @Test("An address that sends made-up device tokens uses up its own hourly budget")
    func addressSendingMadeUpTokensUsesUpOwnBudget() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns, newPubkeyPerIPRatePerHour: 2)

        #expect(try await register(Client(), token: madeUpToken(1), from: "203.0.113.1", on: router) == 400)
        #expect(try await register(Client(), token: madeUpToken(2), from: "203.0.113.1", on: router) == 400)
        #expect(try await register(Client(), token: madeUpToken(3), from: "203.0.113.1", on: router) == 429)
        // The third request was refused before APNs was asked.
        #expect(apns.requests.count == 2)
    }

    @Test("A stored registration is removed when APNs stops accepting its device token")
    func storedRegistrationRemovedWhenTokenRejected() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let subscriptionChanges = Recorder<Bool>()
        let replicatedRemovals = Recorder<String>()
        let router = try makeRouter(
            store: store,
            apns: apns,
            onSubscriptionsChanged: { subscriptionChanges.append(true) },
            onUnregisterReplicated: { pubkey, token, _ in replicatedRemovals.append(pubkey + ":" + token) }
        )
        let client = try Client()
        let token = apns.issueToken(1)

        #expect(try await register(client, token: token, from: "198.51.100.1", on: router) == 200)
        #expect(store.pubkeyCount == 1)
        #expect(subscriptionChanges.values.count == 1)

        apns.revoke(token)
        #expect(try await register(client, token: token, from: "198.51.100.1", on: router, sequence: 1) == 400)
        #expect(store.pubkeyCount == 0)
        #expect(replicatedRemovals.values == [client.pubkeyHex + ":" + token])
        #expect(subscriptionChanges.values.count == 2)
    }

    @Test("A registration is stored when APNs gives no answer about the device token")
    func registrationStoredWhenAPNsGivesNoAnswer() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)

        apns.begin(.status(503))
        #expect(try await register(Client(), token: apns.issueToken(1), from: "198.51.100.1", on: router) == 200)
        apns.begin(.noAnswer)
        #expect(try await register(Client(), token: apns.issueToken(2), from: "198.51.100.2", on: router) == 200)
        #expect(store.pubkeyCount == 2)
    }

    /// Lets the client unregister while the gateway waits for APNs. Returns the status codes.
    private func registerWithUnregisterDuringCheck(
        _ client: Client,
        token: String,
        apns: FakeAPNs,
        on router: PushGatewayRouter,
        sequence: Int = 0
    ) async throws -> (register: Int, unregister: [Int]) {
        let body: [String: Any] = ["token": token, "pubkey": client.pubkeyHex]
        let unregisterRequest = try signedRequest("/v1/unregister", body: body, client: client, from: "198.51.100.1")
        let unregisterStatus = Recorder<Int>()
        apns.duringNextCheck {
            unregisterStatus.append(await router.handle(unregisterRequest, now: Self.now).statusCode)
        }
        let status = try await register(client, token: token, from: "198.51.100.1", on: router, sequence: sequence)
        return (status, unregisterStatus.values)
    }

    @Test("An unregister during the device token check wins over the first registration")
    func unregisterDuringCheckWinsOverFirstRegistration() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)
        let client = try Client()
        let token = apns.issueToken(1)

        let statuses = try await registerWithUnregisterDuringCheck(client, token: token, apns: apns, on: router)
        #expect(statuses.register == 409)
        #expect(statuses.unregister == [200])
        #expect(store.pubkeyCount == 0)

        // The old unregister does not block the next registration.
        #expect(try await register(client, token: token, from: "198.51.100.1", on: router, sequence: 1) == 200)
        #expect(store.pubkeyCount == 1)
    }

    @Test("An unregister during the device token check wins over a refresh")
    func unregisterDuringCheckWinsOverRefresh() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)
        let client = try Client()
        let token = apns.issueToken(1)
        #expect(try await register(client, token: token, from: "198.51.100.1", on: router) == 200)

        let statuses = try await registerWithUnregisterDuringCheck(client, token: token, apns: apns, on: router, sequence: 1)
        #expect(statuses.register == 409)
        #expect(statuses.unregister == [200])
        #expect(store.pubkeyCount == 0)
    }

    @Test("A registration is not stored when the client disconnects during the device token check", arguments: [true, false])
    func registrationNotStoredWhenClientDisconnects(apnsAnswers: Bool) async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)
        let client = try Client()
        let token = apns.issueToken(1)
        if !apnsAnswers {
            apns.begin(.noAnswer)
        }

        // The server cancels the task of a request when its client disconnects.
        apns.duringNextCheck { withUnsafeCurrentTask { $0?.cancel() } }
        let request = Task { try await register(client, token: token, from: "198.51.100.1", on: router) }
        #expect(try await request.value == 503)
        #expect(store.pubkeyCount == 0)
    }

    @Test("A registration that ends during the device token check gives its hourly place back")
    func registrationEndedDuringCheckGivesHourlyPlaceBack() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns, newPubkeyGlobalRatePerHour: 1)

        let unregistered = apns.issueToken(1)
        #expect(try await registerWithUnregisterDuringCheck(Client(), token: unregistered, apns: apns, on: router).register == 409)

        let disconnected = apns.issueToken(2)
        apns.duringNextCheck { withUnsafeCurrentTask { $0?.cancel() } }
        let request = Task { try await register(Client(), token: disconnected, from: "203.0.113.1", on: router) }
        #expect(try await request.value == 503)

        #expect(try await register(Client(), token: apns.issueToken(3), from: "198.51.100.2", on: router) == 200)
    }

    @Test("The device token is checked with one silent push")
    func deviceTokenCheckedWithOneSilentPush() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)
        let token = apns.issueToken(1)

        #expect(try await register(Client(), token: token, from: "198.51.100.1", on: router) == 200)

        let requests = apns.requests
        #expect(requests.count == 1)
        let push = try #require(requests.first)
        #expect(push.url?.absoluteString == "https://api.push.apple.com/3/device/\(token)")
        #expect(push.value(forHTTPHeaderField: "apns-push-type") == "background")
        #expect(push.value(forHTTPHeaderField: "apns-priority") == "5")
        let body = try #require(push.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["aps"] as? [String: Int] == ["content-available": 1])
    }

    @Test("The check is on unless the environment switches it off")
    func checkIsOnUnlessEnvironmentSwitchesItOff() async throws {
        #expect(PushGatewayRouter.defaultVerifyDeviceTokenWithAPNs(environment: [:]))
        #expect(PushGatewayRouter.defaultVerifyDeviceTokenWithAPNs(environment: ["REGISTER_VERIFY_DEVICE_TOKEN": "1"]))
        for value in ["0", "false", " No "] {
            #expect(!PushGatewayRouter.defaultVerifyDeviceTokenWithAPNs(environment: ["REGISTER_VERIFY_DEVICE_TOKEN": value]))
        }

        // Switched off, the gateway stores what it is given and sends no push for it.
        let apns = FakeAPNs()
        let store = RegistrationStore(now: { Self.now })
        let router = try makeRouter(store: store, apns: apns, verifyDeviceTokenWithAPNs: false)
        #expect(try await register(Client(), token: madeUpToken(1), from: "203.0.113.1", on: router) == 200)
        #expect(store.pubkeyCount == 1)
        #expect(apns.requests.isEmpty)
    }

    @Test("A device token cannot be moved to more public keys than its limit")
    func deviceTokenCannotBeMovedToMorePublicKeysThanLimit() async throws {
        let apns = FakeAPNs()
        let store = RegistrationStore(maxPubkeysPerDeviceToken: 1, now: { Self.now })
        let router = try makeRouter(store: store, apns: apns)
        let first = try Client()
        let second = try Client()
        let entryToken = apns.issueToken(1)
        let sharedToken = apns.issueToken(2)

        // The first key ends up holding only the shared token.
        #expect(try await register(first, token: entryToken, from: "198.51.100.1", on: router) == 200)
        #expect(try await register(first, token: sharedToken, from: "198.51.100.1", on: router) == 200)
        #expect(try await unregister(first, token: entryToken, from: "198.51.100.1", on: router) == 200)

        // A second key cannot add the shared token as a further device: the first key
        // still holds it, and the limit here is one key for each token.
        #expect(try await register(second, token: entryToken, from: "198.51.100.1", on: router) == 200)
        #expect(try await register(second, token: sharedToken, from: "198.51.100.1", on: router) == 429)
        #expect(store.devices(forPubkeyHex: second.pubkeyHex, now: Self.now).map(\.token) == [entryToken])
    }
}
