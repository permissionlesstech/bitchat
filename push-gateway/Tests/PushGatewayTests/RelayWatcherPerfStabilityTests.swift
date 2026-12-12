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
        let clockLock = NSLock()
        var currentNow = baseDate
        let getNow: @Sendable () -> Date = { clockLock.withLock { currentNow } }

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
        clockLock.withLock { currentNow = baseDate.addingTimeInterval(30 * 24 * 60 * 60 + 60) }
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
}
