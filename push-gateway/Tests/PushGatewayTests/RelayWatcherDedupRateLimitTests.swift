//
// RelayWatcherDedupRateLimitTests.swift
// PushGatewayTests
//

import BitSecp256k1
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PushGatewayCore

struct RelayWatcherDedupRateLimitTests {
    private final class LockedList<Element: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Element] = []
        func append(_ value: Element) { lock.withLock { values.append(value) } }
        var snapshot: [Element] { lock.withLock { values } }
    }

    private struct SignedGiftWrapEvent: Sendable {
        let id: String
        let pubkey: String
        let createdAt: Int
        let tags: [[String]]
        let content: String
        let sig: String

        func makeRelayFrame(subID: String, overrideSig: String? = nil, overrideContent: String? = nil) throws -> String {
            let event: [String: Any] = [
                "id": id,
                "pubkey": pubkey,
                "created_at": createdAt,
                "kind": 1059,
                "tags": tags,
                "content": overrideContent ?? content,
                "sig": overrideSig ?? sig
            ]
            let data = try JSONSerialization.data(withJSONObject: ["EVENT", subID, event])
            return try #require(String(bytes: data, encoding: .utf8))
        }
    }

    private func makeSignedGiftWrap(
        recipientPubkey: String,
        createdAt: Int,
        content: String
    ) throws -> SignedGiftWrapEvent {
        let key = try BitSecp256k1.SchnorrPrivateKey()
        let pubkeyHex = key.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
        let tags: [[String]] = [["p", recipientPubkey]]
        let serialized: [Any] = [0, pubkeyHex, createdAt, 1059, tags, content]
        let jsonBytes = try JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes])
        let digest = Data(SHA256.hash(data: jsonBytes))
        let id = digest.map { String(format: "%02x", $0) }.joined()
        let sig = try key.sign(message: Array(digest), auxiliaryRand: [UInt8](repeating: 5, count: 32))
        let sigHex = sig.map { String(format: "%02x", $0) }.joined()
        return SignedGiftWrapEvent(
            id: id,
            pubkey: pubkeyHex,
            createdAt: createdAt,
            tags: tags,
            content: content,
            sig: sigHex
        )
    }

    private func flippedHexSignature(_ sig: String) -> String {
        guard let first = sig.first else { return sig }
        let replacement = (first == "0") ? "1" : "0"
        return replacement + String(sig.dropFirst())
    }

    private func makeCapturingAPNS(
        deliveredEvents: LockedList<String>,
        delayMs: Int = 15
    ) throws -> APNSClient {
        let p256 = P256.Signing.PrivateKey()
        return try APNSClient(
            config: APNSConfiguration(
                keyID: "KEY1234567",
                teamID: "L3N5LHJD5Y",
                defaultBundleID: "chat.bitchat",
                privateKeyPEM: p256.pemRepresentation
            ),
            sendRequest: { req in
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                if let body = req.httpBody,
                   let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let eventID = json["event_id"] as? String {
                    deliveredEvents.append(eventID)
                }
                guard let url = req.url,
                      let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/2",
                        headerFields: nil
                      ) else {
                    throw URLError(.badURL)
                }
                return (Data(), resp)
            }
        )
    }

    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        pollMs: Int = 5,
        _ condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(for: .milliseconds(pollMs))
        }
    }

    /// Runs `closures` concurrently across dedicated OS threads synchronized behind a
    /// start gate so all sibling relays hit `handleRelayMessage` simultaneously even on
    /// 2-vCPU CI runners without risking libdispatch pool starvation.
    private func runConcurrently(_ closures: [@Sendable () -> Void]) async {
        final class BarrierState: @unchecked Sendable {
            let readyGroup = DispatchGroup()
            let doneGroup = DispatchGroup()
            let startGate = DispatchSemaphore(value: 0)
        }
        let barrier = BarrierState()
        await withCheckedContinuation { continuation in
            for work in closures {
                barrier.readyGroup.enter()
                barrier.doneGroup.enter()
                let thread = Thread {
                    barrier.readyGroup.leave()
                    _ = barrier.startGate.wait(timeout: .now() + 1.0)
                    work()
                    barrier.doneGroup.leave()
                }
                thread.start()
            }
            _ = barrier.readyGroup.wait(timeout: .now() + 1.0)
            for _ in closures {
                barrier.startGate.signal()
            }
            barrier.doneGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                continuation.resume()
            }
        }
    }

    private func attachLiveRelays(
        _ watcher: RelayWatcher,
        count: Int
    ) throws -> [(key: String, subID: String)] {
        var relays: [(key: String, subID: String)] = []
        for idx in 1...count {
            let key = "wss://relay\(idx).example"
            let subID = try #require(watcher.attachSimulatedRelay(key: key) { _ in })
            watcher.handleRelayMessage(#"["EOSE","\#(subID)"]"#, fromRelay: key)
            relays.append((key: key, subID: subID))
        }
        return relays
    }

    @Test("4 concurrent sibling relays delivering the same gift wrap consume exactly 1 rate-limit token, 1 APNs push, and 1 BIP-340 verify")
    func concurrentSiblingRelaysConsumeOneRateLimitTokenAndOneSchnorrVerify() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let recipient = String(repeating: "a", count: 64)
        let deviceToken = String(repeating: "11", count: 32)
        let store = RegistrationStore(now: { baseNow })
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(
                token: deviceToken,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow
            ),
            now: baseNow
        )

        let deliveredEvents = LockedList<String>()
        let apns = try makeCapturingAPNS(deliveredEvents: deliveredEvents, delayMs: 20)
        // Rate limit of 2 pushes/min: if 4 concurrent relays double-charged on event #1,
        // event #2 at the exact same timestamp would be rate-limited and dropped.
        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            maxPushesPerMinutePerPubkey: 2,
            now: { baseNow }
        )
        watcher.start()
        defer { watcher.stop() }

        let relays = try attachLiveRelays(watcher, count: 4)
        let ts = Int(baseNow.timeIntervalSince1970) - 5

        let event1 = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts, content: "dm-1")
        let frames1 = try relays.map { try (key: $0.key, frame: event1.makeRelayFrame(subID: $0.subID)) }
        await runConcurrently(frames1.map { item in
            { watcher.handleRelayMessage(item.frame, fromRelay: item.key) }
        })

        try await waitUntil { deliveredEvents.snapshot.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(deliveredEvents.snapshot == [event1.id])
        #expect(watcher.signatureVerificationCountForTesting == 1)

        // Event #2 at identical `baseNow` (zero refill) MUST succeed across 4 concurrent relays,
        // proving event #1 consumed exactly 1 of the 2 available tokens.
        let event2 = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts + 1, content: "dm-2")
        let frames2 = try relays.map { try (key: $0.key, frame: event2.makeRelayFrame(subID: $0.subID)) }
        await runConcurrently(frames2.map { item in
            { watcher.handleRelayMessage(item.frame, fromRelay: item.key) }
        })

        try await waitUntil { deliveredEvents.snapshot.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(deliveredEvents.snapshot == [event1.id, event2.id])
        #expect(watcher.signatureVerificationCountForTesting == 2)

        // Event #3 at identical `baseNow` MUST now be rate-limited (both tokens consumed by event1 + event2).
        let event3 = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts + 2, content: "dm-3")
        let frame3 = try event3.makeRelayFrame(subID: relays[0].subID)
        watcher.handleRelayMessage(frame3, fromRelay: relays[0].key)
        try await Task.sleep(for: .milliseconds(60))
        #expect(deliveredEvents.snapshot == [event1.id, event2.id])
    }

    @Test("Forged signature or tampered content for the same event ID never poisons dedup or consumes rate-limit tokens")
    func forgedSignatureForSameEventIDDoesNotPoisonDedupOrConsumeRateLimit() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let recipient = String(repeating: "b", count: 64)
        let deviceToken = String(repeating: "22", count: 32)
        let store = RegistrationStore(now: { baseNow })
        store.register(
            pubkeyHex: recipient,
            device: DeviceRegistration(
                token: deviceToken,
                platform: "ios",
                bundleID: "chat.bitchat",
                sandbox: false,
                silentOnly: false,
                updatedAt: baseNow
            ),
            now: baseNow
        )

        let deliveredEvents = LockedList<String>()
        let apns = try makeCapturingAPNS(deliveredEvents: deliveredEvents, delayMs: 10)
        // Strict 1-token bucket: if any forged frame consumed a token, the genuine event would fail.
        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            maxPushesPerMinutePerPubkey: 1,
            now: { baseNow }
        )
        watcher.start()
        defer { watcher.stop() }

        let relays = try attachLiveRelays(watcher, count: 4)
        let ts = Int(baseNow.timeIntervalSince1970) - 5
        let genuine = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts, content: "genuine-cipher")
        let badSig = flippedHexSignature(genuine.sig)

        // 1. Forged frames arriving BEFORE the genuine event must neither deliver nor poison dedup.
        let forgedSigFrame0 = try genuine.makeRelayFrame(subID: relays[0].subID, overrideSig: badSig)
        let tamperedContentFrame1 = try genuine.makeRelayFrame(subID: relays[1].subID, overrideContent: "tampered")
        watcher.handleRelayMessage(forgedSigFrame0, fromRelay: relays[0].key)
        watcher.handleRelayMessage(tamperedContentFrame1, fromRelay: relays[1].key)
        try await Task.sleep(for: .milliseconds(40))
        #expect(deliveredEvents.snapshot.isEmpty)
        #expect(!store.hasSeenEvent(genuine.id, now: baseNow))

        // 2. Concurrent race: 3 rogue relays with forged signatures + 1 honest relay with genuine event.
        let raceItems: [(key: String, frame: String)] = [
            (relays[0].key, try genuine.makeRelayFrame(subID: relays[0].subID, overrideSig: badSig)),
            (relays[1].key, try genuine.makeRelayFrame(subID: relays[1].subID, overrideContent: "tampered-race")),
            (relays[2].key, try genuine.makeRelayFrame(subID: relays[2].subID)),
            (relays[3].key, try genuine.makeRelayFrame(subID: relays[3].subID, overrideSig: badSig))
        ]
        await runConcurrently(raceItems.map { item in
            { watcher.handleRelayMessage(item.frame, fromRelay: item.key) }
        })

        try await waitUntil { deliveredEvents.snapshot.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(deliveredEvents.snapshot == [genuine.id])
        #expect(store.hasSeenEvent(genuine.id, now: baseNow))
    }

    @Test("Multi-device recipient receiving concurrent sibling-relay frames consumes a single rate-limit token per unique gift wrap")
    func concurrentSiblingRelaysWithMultipleDevicesConsumeSingleToken() async throws {
        let baseNow = Date(timeIntervalSince1970: 1_750_000_000)
        let recipient = String(repeating: "c", count: 64)
        let store = RegistrationStore(now: { baseNow })
        for tokenByte in ["33", "44"] {
            store.register(
                pubkeyHex: recipient,
                device: DeviceRegistration(
                    token: String(repeating: tokenByte, count: 32),
                    platform: "ios",
                    bundleID: "chat.bitchat",
                    sandbox: false,
                    silentOnly: false,
                    updatedAt: baseNow
                ),
                now: baseNow
            )
        }

        let deliveredEvents = LockedList<String>()
        let apns = try makeCapturingAPNS(deliveredEvents: deliveredEvents, delayMs: 15)
        let watcher = RelayWatcher(
            relayURLs: [],
            store: store,
            apns: apns,
            maxPushesPerMinutePerPubkey: 2,
            now: { baseNow }
        )
        watcher.start()
        defer { watcher.stop() }

        let relays = try attachLiveRelays(watcher, count: 4)
        let ts = Int(baseNow.timeIntervalSince1970) - 5

        let event1 = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts, content: "multi-1")
        let frames1 = try relays.map { try (key: $0.key, frame: event1.makeRelayFrame(subID: $0.subID)) }
        await runConcurrently(frames1.map { item in
            { watcher.handleRelayMessage(item.frame, fromRelay: item.key) }
        })

        try await waitUntil { deliveredEvents.snapshot.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(deliveredEvents.snapshot == [event1.id, event1.id])
        #expect(watcher.signatureVerificationCountForTesting == 1)

        // Second unique event at the same `baseNow` delivers to both devices as well (2 more APNs calls).
        let event2 = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts + 1, content: "multi-2")
        let frames2 = try relays.map { try (key: $0.key, frame: event2.makeRelayFrame(subID: $0.subID)) }
        await runConcurrently(frames2.map { item in
            { watcher.handleRelayMessage(item.frame, fromRelay: item.key) }
        })

        try await waitUntil { deliveredEvents.snapshot.count == 4 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(deliveredEvents.snapshot.filter { $0 == event2.id }.count == 2)
        #expect(watcher.signatureVerificationCountForTesting == 2)

        // Third unique event is rate-limited.
        let event3 = try makeSignedGiftWrap(recipientPubkey: recipient, createdAt: ts + 2, content: "multi-3")
        watcher.handleRelayMessage(try event3.makeRelayFrame(subID: relays[0].subID), fromRelay: relays[0].key)
        try await Task.sleep(for: .milliseconds(50))
        #expect(deliveredEvents.snapshot.count == 4)
    }
}
