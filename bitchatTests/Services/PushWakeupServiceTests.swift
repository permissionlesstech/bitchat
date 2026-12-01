//
// PushWakeupServiceTests.swift
// bitchatTests
//
// Tests for zero-knowledge blinded push wake-ups: rotating wake tags, Tor-routed
// registration, Stealth Mode hard-disable, silent push fetch orchestration,
// and panic wipe cleanup.
//

import BitFoundation
import Combine
import Foundation
import Testing
@testable import bitchat

struct PushWakeupServiceTests {

    @Test func blindedWakeTagRotatesDailyAndIsDeterministicWithinDay() throws {
        let identity = try NostrIdentity.generate()
        let day1a = Date(timeIntervalSince1970: 1_700_000_000)
        let day1b = day1a.addingTimeInterval(600)
        let day2 = day1a.addingTimeInterval(86_400)

        let tag1a = PushWakeupService.blindedWakeTag(nostrPrivateKey: identity.privateKey, date: day1a)
        let tag1b = PushWakeupService.blindedWakeTag(nostrPrivateKey: identity.privateKey, date: day1b)
        let tag2 = PushWakeupService.blindedWakeTag(nostrPrivateKey: identity.privateKey, date: day2)

        #expect(tag1a.count == 64)
        #expect(tag1a == tag1b)
        #expect(tag1a != tag2)
    }

    @Test @MainActor func registrationSendsBlindedTagAndStealthModeWipesToken() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let isStealth = MutableFlag(false)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { true },
                awaitTorReady: { true },
                isStealthMode: { isStealth.value },
                performRequest: { req in
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(service.hasDeviceToken)

        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        if case .registered(let host, _) = service.state {
            #expect(host == "push.bitchat.free")
        } else {
            Issue.record("Expected registered state, got \(service.state)")
        }

        let regReq = try #require(requestBox.last)
        #expect(regReq.url?.absoluteString == "https://push.bitchat.free/v1/register")
        let authHeader = try #require(regReq.value(forHTTPHeaderField: "Authorization"))
        #expect(authHeader.hasPrefix("Nostr "))
        let authPayloadData = try #require(Data(base64Encoded: String(authHeader.dropFirst(6))))
        let authEvent = try JSONDecoder().decode(NostrEvent.self, from: authPayloadData)
        #expect(authEvent.kind == NostrProtocol.EventKind.httpAuth.rawValue)
        #expect(authEvent.pubkey == identity.publicKeyHex)

        let bodyData = try #require(regReq.httpBody)
        let bodyJSON = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(bodyJSON["bundle_id"] as? String == BitchatApp.bundleID)
        #expect(bodyJSON["silent_only"] as? Bool == false)
        #expect(bodyJSON["sandbox"] is Bool)

        // Background wake fetch returns .newData when messages arrive
        let outcome = await service.performBackgroundWakeFetch(budgetSeconds: 5) { 2 }
        #expect(outcome == .newData)

        // Stealth mode unregisters and deletes APNs token from keychain
        isStealth.value = true
        await service.handleStealthModeActivated()
        #expect(service.state == .disabled)
        #expect(!service.hasDeviceToken)
        #expect(requestBox.last?.url?.absoluteString == "https://push.bitchat.free/v1/unregister")

        // Background fetch in Stealth Mode returns .noData immediately
        let stealthOutcome = await service.performBackgroundWakeFetch(budgetSeconds: 5) { 5 }
        #expect(stealthOutcome == .noData)
    }

    @Test @MainActor func panicWipeDeletesTokenAndSettings() throws {
        let suiteName = "push-panic-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { false },
                isTorEnabled: { true },
                awaitTorReady: { false },
                isStealthMode: { false },
                performRequest: { _ in throw URLError(.notConnectedToInternet) },
                currentNostrIdentity: { nil },
                requestSystemPushRegistration: {},
                now: { Date() }
            )
        )

        service.updateDeviceToken(Data([0x01, 0x02, 0x03]))
        PushWakeupSettings.setEnabled(true, in: defaults)
        PushWakeupSettings.setGatewayURL("https://push.example.com", in: defaults)
        #expect(service.hasDeviceToken)

        service.resetForPanic()
        #expect(!service.hasDeviceToken)
        #expect(service.state == .disabled)
        #expect(PushWakeupSettings.gatewayURL(in: defaults).isEmpty)
        #expect(PushWakeupSettings.effectiveGatewayURL(in: defaults) == PushWakeupSettings.defaultGatewayURL)
        #expect(!PushWakeupSettings.isEnabled(in: defaults))
    }

    @Test func extensionDeliveredEventIDsConsumeOnceAndSeenEventIDsSyncAndClear() throws {
        let suiteName = "push-ext-dedup-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(["gw-outer-1", "msg-inner-1"], forKey: PushNotificationExtensionBridge.deliveredEventIDsKey)
        // Matching by outer gift-wrap ID (e.g. compressed bitchat1: or rumor without id)
        // consumes all matching markers for that DM once.
        #expect(PushNotificationExtensionBridge.consumeDeliveredEventIDs(["msg-inner-1", "gw-outer-1"], in: defaults))
        #expect(!PushNotificationExtensionBridge.consumeDeliveredEventIDs(["gw-outer-1"], in: defaults))
        #expect(!PushNotificationExtensionBridge.consumeDeliveredEventIDs(["msg-inner-1"], in: defaults))

        // Main app records seen DM IDs for the Notification Service Extension to suppress late replays.
        PushNotificationExtensionBridge.recordSeenEventIDs(["gw-seen-1", "msg-seen-1", "gw-seen-1"], in: defaults)
        let seen = defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) ?? []
        #expect(seen == ["gw-seen-1", "msg-seen-1"])

        PushNotificationExtensionBridge.clearAll(in: defaults)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == nil)
    }

    @Test @MainActor func deletedPrivateChatTombstonesPersistAndBlockNostrReplay() throws {
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tombstone-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("private-chats.sealed")

        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let senderHex = String(repeating: "a", count: 64)
        let peerID = PeerID(nostr_: senderHex)

        let store1 = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        store1.recordDeletedPrivateMessages(
            messageIDs: ["msg-old-1"],
            keys: [peerID.id, senderHex],
            deletedAt: deletedAt
        )
        store1.save(
            from: ConversationStore(),
            nostrKeyMapping: [:],
            now: deletedAt,
            synchronous: true
        )

        // Simulate cold app restart
        let store2 = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let loaded = store2.load(now: deletedAt.addingTimeInterval(60))
        #expect(loaded != nil)
        #expect(store2.isDeletedPrivateMessage(
            messageID: "msg-old-1",
            peerID: peerID,
            senderPubkey: senderHex,
            timestamp: deletedAt.addingTimeInterval(-30)
        ))
        // Different message ID from before deletion watermark is also blocked
        #expect(store2.isDeletedPrivateMessage(
            messageID: "msg-old-2",
            peerID: peerID,
            senderPubkey: senderHex,
            timestamp: deletedAt.addingTimeInterval(-5)
        ))
        // Brand-new message sent AFTER deletion arrives normally
        #expect(!store2.isDeletedPrivateMessage(
            messageID: "msg-new-1",
            peerID: peerID,
            senderPubkey: senderHex,
            timestamp: deletedAt.addingTimeInterval(5)
        ))
    }

    @Test @MainActor func encryptedHistoryPersistsNostrWireModeAcrossRestarts() throws {
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("wiremode-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("private-chats.sealed")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let senderHex = String(repeating: "b", count: 64)
        let peerID = PeerID(nostr_: senderHex)

        let conversations = ConversationStore()
        _ = conversations.append(
            BitchatMessage(
                id: "nip17-msg-1",
                sender: "anon#bbbb",
                content: "hello from damus",
                timestamp: now,
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: .directPeer(peerID)
        )

        let store1 = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        store1.save(
            from: conversations,
            nostrKeyMapping: [peerID: senderHex],
            nostrWireModesByPubkey: [senderHex: NostrPeerWireMode.standardNIP17Plaintext.rawValue],
            now: now,
            synchronous: true
        )

        let store2 = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let restored = try #require(store2.load(now: now.addingTimeInterval(60)))
        #expect(restored.nostrWireModesByPubkey[senderHex] == NostrPeerWireMode.standardNIP17Plaintext.rawValue)
    }

    @Test @MainActor func disablingPushWhileAwaitingTorInvalidatesPendingRegistration() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-cancel-race-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let torGate = AsyncGate()

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { true },
                awaitTorReady: {
                    await torGate.wait()
                    return true
                },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))

        // Start enabling push (suspends waiting for Tor readiness)
        let enableTask = Task { @MainActor in
            await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        }
        await torGate.waitUntilWaiting()

        // User disables push before Tor comes up
        let disableTask = Task { @MainActor in
            await service.configure(enabled: false, gatewayURL: "https://push.bitchat.free")
        }
        // Release Tor gate so both suspended tasks can proceed
        await torGate.open()
        await enableTask.value
        await disableTask.value

        #expect(service.state == .disabled)
        #expect(!PushWakeupSettings.isEnabled(in: defaults))
        #expect(!requestBox.all.contains(where: { $0.url?.path == "/v1/register" }))
    }

    @Test @MainActor func switchingGatewayUnregistersPreviousBeforeRegisteringReplacement() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-switch-gw-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))

        // Register at gateway A
        await service.configure(enabled: true, gatewayURL: "https://old-gw.example.com")
        // Switch to gateway B -> must unregister old-gw BEFORE registering new-gw
        await service.configure(enabled: true, gatewayURL: "https://new-gw.example.com")
        // Disable while passing an edited URL -> must still unregister new-gw (the registered gateway)
        await service.configure(enabled: false, gatewayURL: "https://edited-unused.example.com")

        let urls = requestBox.all.compactMap { $0.url?.absoluteString }
        #expect(urls == [
            "https://old-gw.example.com/v1/register",
            "https://old-gw.example.com/v1/unregister",
            "https://new-gw.example.com/v1/register",
            "https://new-gw.example.com/v1/unregister"
        ])
    }

    @Test @MainActor func replacingIdentityUnregistersPreviousIdentityBeforeRegisteringNew() async throws {
        let oldIdentity = try NostrIdentity.generate()
        let newIdentity = try NostrIdentity.generate()
        let suiteName = "push-replace-id-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let activeIdentity = MutableBox<NostrIdentity?>(oldIdentity)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { activeIdentity.value },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")

        // Replace identity (backup restore / device link)
        activeIdentity.value = newIdentity
        await service.handleIdentityReplaced(previousIdentity: oldIdentity)

        let requests = requestBox.all
        #expect(requests.count == 3)
        #expect(requests.map { $0.url?.absoluteString } == [
            "https://push.bitchat.free/v1/register",
            "https://push.bitchat.free/v1/unregister",
            "https://push.bitchat.free/v1/register"
        ])

        // Verify NIP-98 auth + body pubkey on unregister used oldIdentity, and re-register used newIdentity
        func authPubkey(for req: URLRequest) throws -> String {
            let header = try #require(req.value(forHTTPHeaderField: "Authorization"))
            let data = try #require(Data(base64Encoded: String(header.dropFirst(6))))
            return try JSONDecoder().decode(NostrEvent.self, from: data).pubkey
        }
        func bodyPubkey(for req: URLRequest) throws -> String {
            let data = try #require(req.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(json["pubkey"] as? String)
        }

        #expect(try authPubkey(for: requests[0]) == oldIdentity.publicKeyHex)
        #expect(try authPubkey(for: requests[1]) == oldIdentity.publicKeyHex)
        #expect(try bodyPubkey(for: requests[1]) == oldIdentity.publicKeyHex)
        #expect(try authPubkey(for: requests[2]) == newIdentity.publicKeyHex)
        #expect(try bodyPubkey(for: requests[2]) == newIdentity.publicKeyHex)
    }

    @Test @MainActor func panicWipeRevokesSystemPushAndDispatchesPreSignedUnregisterAfterKeychainClear() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-panic-revoke-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let activeIdentity = MutableBox<NostrIdentity?>(identity)
        let unregisteredSystemPush = MutableFlag(false)
        let unregisterArrived = AsyncGate()

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    if req.url?.path == "/v1/unregister" {
                        await unregisterArrived.open()
                    }
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { activeIdentity.value },
                requestSystemPushRegistration: {},
                unregisterSystemPushRegistration: {
                    unregisteredSystemPush.value = true
                },
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")

        // Pre-sign panic revocation BEFORE erasing Keychain (matching ChatViewModel.panicClearAllData)
        let revocationPlan = service.preparePanicRevocation()
        #expect(revocationPlan != nil)

        // Erase Keychain and identity before resetForPanic runs
        _ = keychain.deleteAllKeychainData()
        activeIdentity.value = nil

        service.resetForPanic(revocation: revocationPlan)

        // Local wipe and OS-level APNs shutdown complete synchronously with zero network wait
        #expect(!service.hasDeviceToken)
        #expect(service.state == .disabled)
        #expect(!PushWakeupSettings.isEnabled(in: defaults))
        #expect(unregisteredSystemPush.value)

        // Best-effort gateway /v1/unregister still authenticates with the pre-signed NIP-98 header
        await unregisterArrived.wait()
        let unregReq = try #require(requestBox.all.first(where: { $0.url?.path == "/v1/unregister" }))
        let authHeader = try #require(unregReq.value(forHTTPHeaderField: "Authorization"))
        let authData = try #require(Data(base64Encoded: String(authHeader.dropFirst(6))))
        let authEvent = try JSONDecoder().decode(NostrEvent.self, from: authData)
        #expect(authEvent.pubkey == identity.publicKeyHex)
        let bodyData = try #require(unregReq.httpBody)
        let bodyJSON = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(bodyJSON["pubkey"] as? String == identity.publicKeyHex)
    }

    @Test @MainActor func reenablingPushRequestsSystemRegistrationEvenWithCachedToken() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-reenable-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let systemRegisterCount = MutableBox<Int>(0)
        let systemUnregisterCount = MutableBox<Int>(0)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                isStealthMode: { false },
                performRequest: { req in
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {
                    systemRegisterCount.value += 1
                },
                unregisterSystemPushRegistration: {
                    systemUnregisterCount.value += 1
                },
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        #expect(systemRegisterCount.value == 1)

        await service.configure(enabled: false, gatewayURL: "https://push.bitchat.free")
        #expect(systemUnregisterCount.value == 1)

        // Cached token still exists, yet re-enabling MUST call registerForRemoteNotifications() again
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        #expect(systemRegisterCount.value == 2)
    }

    @Test @MainActor func authenticatedHandoffConsumesOnceEnforcesRecipientAndClearsOnWipe() throws {
        let identityA = try NostrIdentity.generate()
        let identityB = try NostrIdentity.generate()
        let sender = try NostrIdentity.generate()
        let suiteName = "push-handoff-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let nowSec = Int(now.timeIntervalSince1970)
        let handoff1 = PushAuthenticatedHandoff(
            id: "handoff-1",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "rumor-1",
            rumorTimestamp: nowSec,
            decryptedContent: "verified hello",
            storedAt: nowSec
        )
        let handoff2 = PushAuthenticatedHandoff(
            id: "handoff-2",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "rumor-2",
            rumorTimestamp: nowSec,
            decryptedContent: "second hello",
            storedAt: nowSec
        )
        let handoff3 = PushAuthenticatedHandoff(
            id: "handoff-3",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "rumor-3",
            rumorTimestamp: nowSec,
            decryptedContent: "third hello",
            storedAt: nowSec
        )
        let sealed = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [handoff1, handoff2, handoff3],
                nostrPrivateKey: identityA.privateKey
            )
        )
        // Stored bytes must be ChaCha20-Poly1305 ciphertext, never plaintext JSON.
        #expect(sealed.range(of: Data("verified hello".utf8)) == nil)
        #expect(sealed.range(of: Data(sender.publicKeyHex.utf8)) == nil)
        defaults.set(sealed, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        // Wrong local identity (wrong pubkey / private key) must never consume another identity's handoff
        let wrongRecipient = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-1",
            expectedRecipientPubkeyHex: identityB.publicKeyHex,
            nostrPrivateKey: identityB.privateKey,
            now: now,
            in: defaults
        )
        #expect(wrongRecipient == nil)

        // Matching local identity consumes exactly once
        let consumed = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-2",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(consumed == handoff2)
        let replayed = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-2",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(replayed == nil)

        // Routine sync with persistPrivateHistory == false preserves metadata-only handoffs
        // (so cold-launch notification taps still route to the sender) while pruning content-bearing ones.
        let metadataOnlyHandoff = PushAuthenticatedHandoff(
            id: "handoff-meta",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "rumor-meta",
            rumorTimestamp: nowSec,
            decryptedContent: nil,
            storedAt: nowSec
        )
        let mixedSealed = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [handoff3, metadataOnlyHandoff],
                nostrPrivateKey: identityA.privateKey
            )
        )
        defaults.set(mixedSealed, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)
        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: identityA.privateKey,
            hideMessagePreviews: true,
            persistPrivateHistory: false,
            in: defaults
        )
        let prunedContent = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-3",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(prunedContent == nil)
        let preservedMeta = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-meta",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(preservedMeta == metadataOnlyHandoff)

        // Disabling persisted history explicitly clears any pending handoffs immediately
        let sealedBeforeDisable = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [handoff3, metadataOnlyHandoff],
                nostrPrivateKey: identityA.privateKey
            )
        )
        defaults.set(sealedBeforeDisable, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)
        PushNotificationExtensionBridge.syncPersistPrivateHistory(false, in: defaults)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        let afterDisableHistory = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-3",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(afterDisableHistory == nil)

        // Raw unencrypted JSON stored directly in App Group defaults must be rejected
        let rawPlaintextJSON = try JSONEncoder().encode([handoff3])
        defaults.set(rawPlaintextJSON, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)
        let rejectedPlaintext = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-3",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(rejectedPlaintext == nil)

        // Clearing the extension bridge wipes any remaining handoffs
        PushNotificationExtensionBridge.clearAll(in: defaults)
        let afterClear = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "handoff-3",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(afterClear == nil)
    }

    @Test @MainActor func panicWipeWithTorEnabledFailsClosedWhenTorIsNotReady() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-panic-tor-failclosed-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let panicTorChecked = AsyncGate()

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { true },
                awaitTorReady: { true },
                awaitTorReadyForPanic: {
                    await panicTorChecked.open()
                    return false
                },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        let plan = try #require(service.preparePanicRevocation())
        #expect(plan.torEnabled)

        service.resetForPanic(revocation: plan)
        await panicTorChecked.wait()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Must never fall back to clearnet when Tor is unavailable during panic wipe
        #expect(!requestBox.all.contains(where: { $0.url?.path == "/v1/unregister" }))
    }

    @Test @MainActor func forgedRemotePushUserInfoCannotInjectPlaintextWithoutAuthenticatedHandoff() throws {
        let sender = try NostrIdentity.generate()
        let suiteName = "push-runtime-handoff-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let localIdentity = try #require(try idBridge.getCurrentNostrIdentity())

        var deps = AppRuntimeDependencies.live()
        deps.attachNotificationDelegate = { _ in }
        deps.prefetchGeoRelays = {}
        deps.configureVerification = { _ in }
        deps.startNetworkActivation = {}
        deps.startGeohashPresence = {}
        deps.activationAllowedPublisher = { Just(true).eraseToAnyPublisher() }
        deps.nostrIsConnectedPublisher = { Just(false).eraseToAnyPublisher() }
        deps.performMediaMaintenance = {}
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}
        deps.shouldRequestNotificationsAtStart = { false }
        deps.clearDeliveredNotifications = { _ in }
        deps.consumePushAuthenticatedHandoff = { id, expectedRecipient, nostrPrivateKey in
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: id,
                expectedRecipientPubkeyHex: expectedRecipient,
                nostrPrivateKey: nostrPrivateKey,
                in: defaults
            )
        }

        let runtime = AppRuntime(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: deps
        )
        runtime.start()

        // Forged remote APNs payload carrying raw attacker-controlled fields must be ignored.
        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": "forged-handoff-id",
                "senderNostrPubkey": sender.publicKeyHex,
                "decryptedContent": "forged message from compromised gateway",
                "rumorID": "forged-rumor-id",
                "rumorTimestamp": Int(Date().timeIntervalSince1970)
            ]
        )

        let expectedPeerID = PeerID(nostr_: sender.publicKeyHex)
        #expect(runtime.conversations.selectedPrivatePeerID == nil)
        let forgedMessages = runtime.conversations.conversationsByID[.directPeer(expectedPeerID)]?.messages ?? []
        #expect(forgedMessages.isEmpty)

        // Extension-authenticated handoff in App Group storage IS accepted and opened.
        let nowSec = Int(Date().timeIntervalSince1970)
        let verifiedHandoff = PushAuthenticatedHandoff(
            id: "verified-handoff-1",
            recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "verified-rumor-1",
            rumorTimestamp: nowSec,
            decryptedContent: "authentic NIP-17 message",
            storedAt: nowSec
        )
        let sealed = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [verifiedHandoff],
                nostrPrivateKey: localIdentity.privateKey
            )
        )
        defaults.set(sealed, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": "verified-handoff-1"
            ]
        )

        #expect(runtime.conversations.selectedPrivatePeerID == expectedPeerID)
        let messages = runtime.conversations.conversationsByID[.directPeer(expectedPeerID)]?.messages ?? []
        #expect(messages.contains(where: { $0.id == "verified-rumor-1" && $0.content == "authentic NIP-17 message" }))
    }

    @Test func effectiveGatewayURLPinsDefaultWhenCustomOverridesDisallowed() throws {
        let suiteName = "push-pin-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PushWakeupSettings.setGatewayURL("https://custom.example.com", in: defaults)
        #expect(PushWakeupSettings.effectiveGatewayURL(in: defaults, allowCustom: true) == "https://custom.example.com")
        #expect(PushWakeupSettings.effectiveGatewayURL(in: defaults, allowCustom: false) == PushWakeupSettings.defaultGatewayURL)
    }

    @Test @MainActor func refreshRegistrationIfNeededRefreshesOnlyAfterInterval() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-refresh-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableBox<Date>(baseDate)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { true },
                awaitTorReady: { true },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { clock.value }
            )
        )

        service.updateDeviceToken(Data([0xAA, 0xBB, 0xCC, 0xDD]))
        await service.configure(enabled: true, gatewayURL: PushWakeupSettings.defaultGatewayURL)
        #expect(requestBox.all.count == 1)
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == baseDate)

        // Day 3: still fresh, refresh should be a no-op.
        clock.value = baseDate.addingTimeInterval(3 * 24 * 60 * 60)
        await service.refreshRegistrationIfNeeded()
        #expect(requestBox.all.count == 1)

        // Day 7: refresh interval elapsed, should re-register and update lastSyncedAt.
        let day7 = baseDate.addingTimeInterval(PushWakeupSettings.registrationRefreshInterval)
        clock.value = day7
        await service.refreshRegistrationIfNeeded()
        #expect(requestBox.all.count == 2)
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == day7)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waitingCount = 0
    private var waitContinuations: [CheckedContinuation<Void, Never>] = []
    private var observerContinuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        waitingCount += 1
        let observers = observerContinuations
        observerContinuations.removeAll()
        for obs in observers { obs.resume() }
        await withCheckedContinuation { cont in
            waitContinuations.append(cont)
        }
    }

    func waitUntilWaiting() async {
        if waitingCount > 0 || isOpen { return }
        await withCheckedContinuation { cont in
            observerContinuations.append(cont)
        }
    }

    func open() {
        isOpen = true
        let waiters = waitContinuations
        waitContinuations.removeAll()
        for waiter in waiters { waiter.resume() }
        let observers = observerContinuations
        observerContinuations.removeAll()
        for obs in observers { obs.resume() }
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func record(_ req: URLRequest) { lock.withLock { requests.append(req) } }
    var last: URLRequest? { lock.withLock { requests.last } }
    var all: [URLRequest] { lock.withLock { requests } }
}

private final class MutableFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: Bool
    init(_ initial: Bool) { self.raw = initial }
    var value: Bool {
        get { lock.withLock { raw } }
        set { lock.withLock { raw = newValue } }
    }
}

private final class MutableBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { self.storage = initial }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
