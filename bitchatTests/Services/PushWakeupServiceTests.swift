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
import UserNotifications
@testable import Tor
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

        // Rotating APNs token unregisters the replaced token before registering the new one.
        service.updateDeviceToken(Data([0xCA, 0xFE, 0xBA, 0xBE]))
        let rotated = await TestHelpers.waitUntil {
            requestBox.all.count >= 3
        }
        #expect(rotated)
        let paths = requestBox.all.compactMap { $0.url?.path }
        #expect(paths.suffix(2) == ["/v1/unregister", "/v1/register"])
        let unregJSON = try #require(
            requestBox.all[requestBox.all.count - 2].httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        #expect(unregJSON["token"] as? String == "deadbeef")
        let newRegJSON = try #require(
            requestBox.all.last?.httpBody
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        #expect(newRegJSON["token"] as? String == "cafebabe")

        // Background wake fetch returns .newData when messages arrive
        let outcome = await service.performBackgroundWakeFetch(budgetSeconds: 5) { 2 }
        #expect(outcome == .newData)

        // Stealth mode removes the submission record as well as the APNs token.
        #expect(keychain.getIdentityKey(forKey: "pushRegistrationScope.v1")?.count == 32)
        isStealth.value = true
        await service.handleStealthModeActivated()
        #expect(keychain.getIdentityKey(forKey: "pushRegistrationScope.v1") == nil)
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

    @Test @MainActor func backgroundWakeFetchInvokesFetchActionWithoutPreAwaitingTorAndMapsFailures() async throws {
        let suiteName = "push-bg-wake-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let awaitTorCount = MutableBox(0)
        let torReadyGate = AsyncGate()

        let service = PushWakeupService(
            keychain: PreviewKeychainManager(),
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { true },
                awaitTorReady: {
                    awaitTorCount.value += 1
                    await torReadyGate.wait()
                    return true
                },
                isStealthMode: { false },
                performRequest: { _ in throw URLError(.notConnectedToInternet) },
                currentNostrIdentity: { nil },
                requestSystemPushRegistration: {},
                now: { Date() }
            )
        )
        PushWakeupSettings.setEnabled(true, in: defaults)

        // With Tor ON and dormancy active (`torReadyGate` initially closed),
        // `performBackgroundWakeFetch` must enter `fetchAction` immediately
        // instead of stalling on `dependencies.awaitTorReady()`.
        let newDataOutcome = await service.performBackgroundWakeFetch(budgetSeconds: TestConstants.settleTimeout) {
            #expect(awaitTorCount.value == 0)
            await torReadyGate.open()
            return 3
        }
        #expect(newDataOutcome == .newData)
        #expect(awaitTorCount.value == 0)

        let noDataOutcome = await service.performBackgroundWakeFetch(budgetSeconds: TestConstants.settleTimeout) { 0 }
        #expect(noDataOutcome == .noData)

        let nilOutcome = await service.performBackgroundWakeFetch(budgetSeconds: TestConstants.settleTimeout) { nil }
        #expect(nilOutcome == .failed)

        let timeoutOutcome = await service.performBackgroundWakeFetch(budgetSeconds: 1.0) {
            try? await Task.sleep(for: .seconds(30))
            return 1
        }
        #expect(timeoutOutcome == .failed)

        // Panic wipe / Stealth cancellation during wake returns .noData rather than .failed.
        let enteredFetch = AsyncGate()
        let allowFinish = AsyncGate()
        let cancelledByWipeTask = Task { @MainActor in
            await service.performBackgroundWakeFetch(budgetSeconds: TestConstants.settleTimeout) {
                await enteredFetch.open()
                await allowFinish.wait()
                return nil
            }
        }
        await enteredFetch.wait()
        service.resetForPanic()
        await allowFinish.open()
        let wipedOutcome = await cancelledByWipeTask.value
        #expect(wipedOutcome == .noData)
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

    @MainActor
    private func makeRevocationService(
        defaults: UserDefaults, keychain: MockKeychain, identity: NostrIdentity,
        allowed: Bool = true, tor: Bool = true,
        perform: @escaping @Sendable (URLRequest) async throws -> Void = { _ in }
    ) -> PushWakeupService {
        PushWakeupService(keychain: keychain, defaults: defaults, dependencies: .init(
            isNetworkActivationAllowed: { allowed }, isTorEnabled: { tor }, awaitTorReady: { true },
            isStealthMode: { false },
            performRequest: { request in
                try await perform(request)
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            currentNostrIdentity: { identity }, requestSystemPushRegistration: {},
            favorites: { [:] }, blockedNostrPubkeys: { [] }, syncExtensionBridge: { _ in }, now: { Date() }
        ))
    }

    @Test @MainActor func unreadablePriorTokenDoesNotDiscardRegistration() async throws {
        let suite = "push-transient-token-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        let token = Data(repeating: 8, count: 32)
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity)
        service.updateDeviceToken(token)
        await service.configure(enabled: true)
        let synced = try #require(PushWakeupSettings.lastSyncedAt(in: defaults))
        let offline = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity, allowed: false)
        try #require(offline.preparePanicRevocation() != nil)

        keychain.simulatedReadErrorKeys = ["apnsDeviceToken"]
        keychain.simulatedReadError = .deviceLocked
        offline.updateDeviceToken(token)
        keychain.simulatedReadError = nil
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == synced)
        #expect(PushWakeupSettings.registeredGatewayURL(in: defaults) == PushWakeupSettings.defaultGatewayURL)
        #expect(offline.preparePanicRevocation() != nil)
    }

    @Test @MainActor func stealthRemovesTokenEvenIfIdentityChangesDuringUnregister() async throws {
        let suite = "push-stealth-restore-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let oldIdentity = try NostrIdentity.generate()
        let activeIdentity = MutableBox<NostrIdentity?>(oldIdentity)
        let newIdentity = try NostrIdentity.generate()
        let stealth = MutableFlag(false)
        let started = MutableFlag(false)
        let reply = AsyncGate()
        let service = PushWakeupService(keychain: keychain, defaults: defaults, dependencies: .init(
            isNetworkActivationAllowed: { true }, isTorEnabled: { true }, awaitTorReady: { true },
            isStealthMode: { stealth.value },
            performRequest: { request in
                if request.url?.path == "/v1/unregister", !started.value {
                    started.value = true
                    await reply.wait()
                }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            currentNostrIdentity: { activeIdentity.value }, requestSystemPushRegistration: {},
            favorites: { [:] }, blockedNostrPubkeys: { [] }, syncExtensionBridge: { _ in }, now: { Date() }
        ))
        service.updateDeviceToken(Data(repeating: 9, count: 32))
        await service.configure(enabled: true)
        try #require(service.hasDeviceToken)
        stealth.value = true
        let cleanup = Task { await service.handleStealthModeActivated() }
        #expect(await TestHelpers.waitUntil { started.value })
        #expect(keychain.getIdentityKey(forKey: "apnsDeviceToken") == nil)
        #expect(keychain.getIdentityKey(forKey: "pushRegistrationScope.v1") == nil)
        activeIdentity.value = newIdentity
        await service.handleIdentityReplaced(previousIdentity: oldIdentity)
        await reply.open()
        await cleanup.value
        #expect(!service.hasDeviceToken)
        #expect(keychain.getIdentityKey(forKey: "apnsDeviceToken") == nil)
        #expect(service.state == .disabled)
    }

    @Test @MainActor func panicRevocationNeedsASubmissionNotJustPushConsent() async throws {
        let suite = "push-no-submission-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity, allowed: false) { _ in
            Issue.record("No registration should be dispatched")
        }
        service.updateDeviceToken(Data(repeating: 1, count: 32))
        await service.configure(enabled: true)
        #expect(PushWakeupSettings.isEnabled(in: defaults))
        #expect(service.preparePanicRevocation() == nil)
        let relaunched = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity)
        #expect(relaunched.preparePanicRevocation() == nil)
    }

    @Test @MainActor func lostRegistrationReplyAllowsOnlyMatchingRevocationAfterRelaunch() async throws {
        let suite = "push-lost-reply-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        // A direct registration makes one attempt. Re-enable Tor for panic cleanup.
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity, tor: false) { _ in
            throw URLError(.timedOut)
        }
        service.updateDeviceToken(Data(repeating: 2, count: 32))
        await service.configure(enabled: true)
        #expect(PushWakeupSettings.registeredGatewayURL(in: defaults).isEmpty)
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == nil)
        let relaunched = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity, allowed: false)
        try #require(relaunched.preparePanicRevocation() != nil)
        let other = makeRevocationService(defaults: defaults, keychain: keychain, identity: try NostrIdentity.generate())
        #expect(other.preparePanicRevocation() == nil)
        #if DEBUG
        PushWakeupSettings.setGatewayURL("https://other.example", in: defaults)
        #expect(relaunched.preparePanicRevocation() == nil)
        PushWakeupSettings.setGatewayURL(PushWakeupSettings.defaultGatewayURL, in: defaults)
        #endif
        relaunched.updateDeviceToken(Data(repeating: 3, count: 32))
        #expect(relaunched.preparePanicRevocation() == nil)
    }

    @Test @MainActor func panicDuringRegistrationCanRevokeAndLateReplyCannotRestoreEvidence() async throws {
        let suite = "push-during-register-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        let sent = MutableFlag(false)
        let reply = AsyncGate()
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity) { _ in
            sent.value = true
            await reply.wait()
        }
        let token = Data(repeating: 4, count: 32)
        service.updateDeviceToken(token)
        let registration = Task { await service.configure(enabled: true) }
        let submitted = await TestHelpers.waitUntil { sent.value }
        #expect(submitted)
        #expect(service.preparePanicRevocation() != nil)
        service.wipeLocalStateForPanic()
        #expect(keychain.getIdentityKey(forKey: "pushRegistrationScope.v1") == nil)
        await reply.open()
        await registration.value
        #expect(PushWakeupSettings.registeredGatewayURL(in: defaults).isEmpty)
        #expect(keychain.getIdentityKey(forKey: "pushRegistrationScope.v1") == nil)
    }

    @Test @MainActor func legacyConfirmationIsNotAFallbackForUnreadableOrMissingNewEvidence() async throws {
        let suite = "push-legacy-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: identity)
        service.updateDeviceToken(Data(repeating: 5, count: 32))
        let legacyKey = "bitchat.pushWakeup.registeredGatewayURL"
        defaults.set(PushWakeupSettings.defaultGatewayURL + "/", forKey: legacyKey)
        #expect(service.preparePanicRevocation() == nil)
        PushWakeupSettings.setLastSyncedAt(Date(), in: defaults)
        #expect(service.preparePanicRevocation() != nil)
        keychain.simulatedReadErrorKeys = ["pushRegistrationScope.v1"]
        keychain.simulatedReadError = .deviceLocked
        #expect(service.preparePanicRevocation() == nil)
        keychain.simulatedReadError = nil

        await service.configure(enabled: true)
        #expect(defaults.object(forKey: legacyKey) == nil)
        #expect(service.preparePanicRevocation() != nil)
        let other = makeRevocationService(defaults: defaults, keychain: keychain, identity: try NostrIdentity.generate())
        #expect(other.preparePanicRevocation() == nil)
        #expect(keychain.deleteIdentityKey(forKey: "pushRegistrationScope.v1"))
        #expect(service.preparePanicRevocation() == nil)
    }

    @Test @MainActor func failedScopeWriteDoesNotSendOrLoseAnEarlierRegistration() async throws {
        let suite = "push-keychain-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let requests = RequestRecorder()
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: try NostrIdentity.generate()) {
            requests.record($0)
        }
        service.updateDeviceToken(Data(repeating: 6, count: 32))
        keychain.simulatedSaveError = .storageFull
        await service.configure(enabled: true)
        #expect(requests.all.isEmpty)
        #expect(service.preparePanicRevocation() == nil)
        keychain.simulatedSaveError = nil
        await service.syncRegistrationWithGateway()
        keychain.simulatedSaveError = .storageFull
        await service.syncRegistrationWithGateway()
        #expect(requests.all.count == 1)
        #expect(service.preparePanicRevocation() != nil)
    }

    @Test @MainActor func onlyCurrentConfirmedRemovalClearsSubmission() async throws {
        let suite = "push-removal-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let started = MutableFlag(false)
        let reply = AsyncGate()
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: try NostrIdentity.generate()) { request in
            if request.url?.path == "/v1/unregister" {
                started.value = true
                await reply.wait()
            }
        }
        service.updateDeviceToken(Data(repeating: 7, count: 32))
        await service.configure(enabled: true)
        let removal = Task { await service.unregisterFromGateway() }
        let submitted = await TestHelpers.waitUntil { started.value }
        #expect(submitted)
        await service.syncRegistrationWithGateway()
        await reply.open()
        await removal.value
        #expect(service.preparePanicRevocation() != nil)
        await service.unregisterFromGateway()
        #expect(keychain.getIdentityKey(forKey: "pushRegistrationScope.v1") == nil)
        #expect(service.preparePanicRevocation() == nil)
    }

    #if DEBUG
    // Only Debug builds can switch the gateway.
    @Test(arguments: [true, false]) @MainActor
    func tokenCallbackDuringGatewaySwitchKeepsTheNewGateway(rotated: Bool) async throws {
        let suite = "push-switch-callback-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = MockKeychain()
        let requests = RequestRecorder()
        let oldGatewayReply = AsyncGate()
        let service = makeRevocationService(defaults: defaults, keychain: keychain, identity: try NostrIdentity.generate()) { request in
            requests.record(request)
            if request.url?.path == "/v1/unregister" {
                await oldGatewayReply.wait()
            }
        }
        let firstToken = Data(repeating: 10, count: 32)
        let latestToken = rotated ? Data(repeating: 11, count: 32) : firstToken
        service.updateDeviceToken(firstToken)
        await service.configure(enabled: true, gatewayURL: "https://old.example")
        let gatewaySwitch = Task { await service.configure(enabled: true, gatewayURL: "https://new.example") }
        await oldGatewayReply.waitUntilWaiting()

        service.updateDeviceToken(latestToken)
        await TestHelpers.waitForMainQueueTurn()
        // The app calls this each time it becomes active.
        await service.refreshRegistrationIfNeeded()
        // The record of a replaced token goes at once, as outside a switch.
        #expect((keychain.getIdentityKey(forKey: "pushRegistrationScope.v1") == nil) == rotated)
        await oldGatewayReply.open()
        await gatewaySwitch.value

        #expect(PushWakeupSettings.gatewayURL(in: defaults) == "https://new.example")
        #expect(requests.all.compactMap { $0.url?.absoluteString } == [
            "https://old.example/v1/register",
            "https://old.example/v1/unregister",
            "https://new.example/v1/register"
        ])
        let registration = try #require(requests.last?.httpBody)
        let body = try #require(String(bytes: registration, encoding: .utf8))
        #expect(body.contains(latestToken.hexEncodedString()))
        // A panic wipe must reach the gateway that has the latest token.
        #expect(service.preparePanicRevocation()?.request.url?.host == "new.example")
    }

    @Test @MainActor func endOfAnEarlierGatewaySwitchKeepsTheHoldOfALaterOne() async throws {
        let suite = "push-switch-overlap-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = RequestRecorder()
        let earlierReply = AsyncGate()
        let laterReply = AsyncGate()
        let service = makeRevocationService(defaults: defaults, keychain: MockKeychain(), identity: try NostrIdentity.generate()) { request in
            requests.record(request)
            guard request.url?.path == "/v1/unregister" else { return }
            let removals = requests.all.filter { $0.url?.path == "/v1/unregister" }.count
            await (removals == 1 ? earlierReply : laterReply).wait()
        }
        service.updateDeviceToken(Data(repeating: 12, count: 32))
        await service.configure(enabled: true, gatewayURL: "https://old.example")
        let earlier = Task { await service.configure(enabled: true, gatewayURL: "https://skipped.example") }
        await earlierReply.waitUntilWaiting()
        let later = Task { await service.configure(enabled: true, gatewayURL: "https://new.example") }
        await laterReply.waitUntilWaiting()

        await earlierReply.open()
        await earlier.value
        service.updateDeviceToken(Data(repeating: 13, count: 32))
        await TestHelpers.waitForMainQueueTurn()
        await laterReply.open()
        await later.value

        #expect(PushWakeupSettings.gatewayURL(in: defaults) == "https://new.example")
        #expect(requests.all.compactMap { $0.url?.absoluteString } == [
            "https://old.example/v1/register",
            "https://old.example/v1/unregister",
            "https://old.example/v1/unregister",
            "https://new.example/v1/register"
        ])
    }
    #endif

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
                isTorEnabled: { true },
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

    @Test @MainActor func panicWipeWithTorDisabledSkipsClearnetRevocationAndWipesLocalState() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-panic-tor-disabled-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let panicCallbackCalled = MutableFlag(false)
        let unregisteredSystemPush = MutableFlag(false)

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
                performPanicRevocationRequest: { req, _ in
                    panicCallbackCalled.value = true
                    requestBox.record(req)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    return (Data(), resp)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                unregisterSystemPushRegistration: {
                    unregisteredSystemPush.value = true
                },
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        #expect(requestBox.all.count == 1)

        // When Tor is disabled, preparePanicRevocation MUST return nil and resetForPanic
        // MUST NOT transmit the wiped pubkey/token over clearnet (even if a forged plan is passed).
        #expect(service.preparePanicRevocation() == nil)
        let syntheticClearnetPlan = PushWakeupService.PanicRevocationPlan(
            request: URLRequest(url: URL(string: "https://push.bitchat.free/v1/unregister")!),
            torEnabled: false
        )
        service.resetForPanic(revocation: syntheticClearnetPlan)
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(!service.hasDeviceToken)
        #expect(service.state == .disabled)
        #expect(unregisteredSystemPush.value)
        #expect(!panicCallbackCalled.value)
        #expect(!requestBox.all.contains(where: { $0.url?.path == "/v1/unregister" }))
    }

    @Test @MainActor func forgedRemotePushUserInfoCannotInjectPlaintextWithoutAuthenticatedHandoff() throws {
        let sender = try NostrIdentity.generate()
        let suiteName = "push-runtime-handoff-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let localIdentity = try #require(try idBridge.getCurrentNostrIdentity())

        let runtime = makeIsolatedPushRuntime(
            defaults: defaults,
            idBridge: idBridge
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

        // The extension had no route snapshot. The app has since learned this
        // sender's Noise binding and has a separate location-scoped thread.
        let meshContact = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0x58, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let geoID = PeerID(nostr_: meshContact.publicKeyHex)
        runtime.chatViewModel.registerGeoDMGeohash("u4pruy", for: geoID)
        runtime.chatViewModel.registerNostrKeyMapping(meshContact.publicKeyHex, for: geoID)
        runtime.chatViewModel.nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey, nostrPubkey: meshContact.publicKeyHex, nickname: "mesh contact"
        )
        let offlineHandoff = PushAuthenticatedHandoff(
            id: "before-binding", recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: meshContact.publicKeyHex, peerID: nil,
            rumorID: "account-after-mesh", rumorTimestamp: nowSec,
            decryptedContent: "hello over Nostr", storedAt: nowSec
        )
        let encryptedHandoff = PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
            [offlineHandoff], nostrPrivateKey: localIdentity.privateKey
        )
        let handoffBytes = try #require(encryptedHandoff)
        defaults.set(handoffBytes, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)
        runtime.handleNotificationResponse(
            identifier: UUID().uuidString, userInfo: ["bitchat_handoff_id": "before-binding"]
        )
        #expect(runtime.conversations.selectedPrivatePeerID == stableID)
        #expect(runtime.chatViewModel.privateMessages(for: stableID).map(\.id) == ["account-after-mesh"])
        #expect(runtime.chatViewModel.privateMessages(for: geoID).isEmpty)
        #expect(runtime.chatViewModel.geohashForGeoDM(geoID) == "u4pruy")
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

    @Test @MainActor func refreshRegistrationIfNeededRefreshesWhenClockStepsBackward() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-refresh-clock-back-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableBox(baseDate)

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

        // Clock stepped backward: negative elapsed time must not suppress refresh.
        let steppedBack = baseDate.addingTimeInterval(-3600)
        clock.value = steppedBack
        await service.refreshRegistrationIfNeeded()
        #expect(requestBox.all.count == 2)
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == steppedBack)
    }

    @Test @MainActor func refreshRegistrationIfNeededCoalescesConcurrentCallsBeforeTorReady() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-refresh-coalesce-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let torGate = AsyncGate()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableBox(baseDate)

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
                now: { clock.value }
            )
        )

        PushWakeupSettings.setEnabled(false, in: defaults)
        service.updateDeviceToken(Data([0xAA, 0xBB, 0xCC, 0xDD]))
        PushWakeupSettings.setGatewayURL(PushWakeupSettings.defaultGatewayURL, in: defaults)
        PushWakeupSettings.setEnabled(true, in: defaults)

        let firstRefresh = Task { await service.refreshRegistrationIfNeeded() }
        await torGate.waitUntilWaiting()
        #expect(service.state != .registering)

        // A second concurrent refresh (e.g., didBecomeActive right after start) must coalesce.
        let secondRefresh = Task { await service.refreshRegistrationIfNeeded() }
        await Task.yield()
        await Task.yield()

        await torGate.open()
        await firstRefresh.value
        await secondRefresh.value

        #expect(requestBox.all.count == 1)
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == baseDate)

        // Once the first sync finishes, a later due refresh still runs normally.
        let day7 = baseDate.addingTimeInterval(PushWakeupSettings.registrationRefreshInterval)
        clock.value = day7
        await service.refreshRegistrationIfNeeded()
        #expect(requestBox.all.count == 2)
        #expect(PushWakeupSettings.lastSyncedAt(in: defaults) == day7)
    }

    @Test @MainActor func refreshRegistrationIfNeededUnregistersPreviousGatewayOnMismatch() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-refresh-mismatch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = PreviewKeychainManager()
        let requestBox = RequestRecorder()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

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
                now: { baseDate }
            )
        )

        PushWakeupSettings.setEnabled(false, in: defaults)
        service.updateDeviceToken(Data([0xAA, 0xBB, 0xCC, 0xDD]))
        PushWakeupSettings.setGatewayURL(PushWakeupSettings.defaultGatewayURL, in: defaults)
        PushWakeupSettings.setRegisteredGatewayURL("https://old-gateway.example.com", in: defaults)
        PushWakeupSettings.setLastSyncedAt(baseDate, in: defaults)
        PushWakeupSettings.setEnabled(true, in: defaults)

        await service.refreshRegistrationIfNeeded()

        #expect(requestBox.all.map { $0.url?.absoluteString } == [
            "https://old-gateway.example.com/v1/unregister",
            "\(PushWakeupSettings.defaultGatewayURL)/v1/register"
        ])
        #expect(PushWakeupSettings.registeredGatewayURL(in: defaults) == PushWakeupSettings.defaultGatewayURL)
    }

    @Test("syncRegistrationWithGateway enforces Stealth, token, URL, network, Tor, identity, and HTTP failure states")
    @MainActor
    func syncRegistrationWithGatewayGuardsAndUnregister() async throws {
        let suiteName = "push-sync-guards-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()

        let stealth = MutableFlag(true)
        let netAllowed = MutableFlag(true)
        let torEnabled = MutableFlag(true)
        let torReady = MutableFlag(true)
        let hasIdentity = MutableFlag(true)
        let statusCode = MutableBox<Int>(200)
        let shouldThrow = MutableFlag(false)
        let requestBox = RequestRecorder()
        let systemRegCount = MutableBox<Int>(0)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: PushWakeupService.Dependencies(
                isNetworkActivationAllowed: { netAllowed.value },
                isTorEnabled: { torEnabled.value },
                awaitTorReady: { torReady.value },
                isStealthMode: { stealth.value },
                performRequest: { req in
                    requestBox.record(req)
                    if shouldThrow.value {
                        throw URLError(.cannotConnectToHost)
                    }
                    let resp = HTTPURLResponse(url: req.url!, statusCode: statusCode.value, httpVersion: nil, headerFields: nil)!
                    return (Data("err".utf8), resp)
                },
                currentNostrIdentity: { hasIdentity.value ? identity : nil },
                requestSystemPushRegistration: { systemRegCount.value += 1 },
                now: { Date() }
            )
        )

        PushWakeupSettings.setEnabled(true, in: defaults)
        PushWakeupSettings.setGatewayURL("https://push.example.com", in: defaults)

        // 1. Stealth mode -> .disabled
        await service.syncRegistrationWithGateway()
        #expect(service.state == .disabled)
        stealth.value = false

        // 2. Missing APNs device token -> .awaitingToken + requests iOS push registration
        await service.syncRegistrationWithGateway()
        #expect(service.state == .awaitingToken)
        #expect(systemRegCount.value == 1)

        // Seed APNs token with push temporarily disabled so updateDeviceToken doesn't spawn a competing background sync.
        PushWakeupSettings.setEnabled(false, in: defaults)
        service.updateDeviceToken(Data(repeating: 0xAB, count: 32))
        #expect(service.hasDeviceToken == true)
        PushWakeupSettings.setEnabled(true, in: defaults)

        // 3. Invalid gateway URL -> .failed
        PushWakeupSettings.setGatewayURL("http://insecure.example.com", in: defaults)
        await service.syncRegistrationWithGateway()
        if case .failed = service.state {} else { Issue.record("Expected failed state for insecure URL") }
        PushWakeupSettings.setGatewayURL("https://push.example.com", in: defaults)

        // 4. Network disabled -> .failed
        netAllowed.value = false
        await service.syncRegistrationWithGateway()
        if case .failed = service.state {} else { Issue.record("Expected failed state when network disabled") }
        netAllowed.value = true

        // 5. Tor unavailable -> .failed
        torReady.value = false
        await service.syncRegistrationWithGateway()
        if case .failed = service.state {} else { Issue.record("Expected failed state when Tor not ready") }
        #expect(service.preparePanicRevocation() == nil)
        torReady.value = true

        // 6. Missing Nostr identity -> .failed
        hasIdentity.value = false
        await service.syncRegistrationWithGateway()
        if case .failed = service.state {} else { Issue.record("Expected failed state when identity missing") }
        hasIdentity.value = true

        // 7. Gateway HTTP 500 -> .failed("Gateway returned HTTP 500")
        statusCode.value = 500
        await service.syncRegistrationWithGateway()
        #expect(service.state == .failed("Gateway returned HTTP 500"))
        #expect(requestBox.all.count == 1)

        // 8. Thrown transport error (Tor disabled so 1 attempt, no sleep) -> .failed
        torEnabled.value = false
        shouldThrow.value = true
        await service.syncRegistrationWithGateway()
        if case .failed = service.state {} else { Issue.record("Expected failed state on thrown error") }
        #expect(requestBox.all.count == 2)

        // 9. unregisterFromGateway sends signed NIP-98 POST /v1/unregister when online.
        shouldThrow.value = false
        statusCode.value = 200
        await service.unregisterFromGateway(gatewayURL: "https://push.example.com", identity: identity)
        #expect(requestBox.last?.url?.path == "/v1/unregister")
        #expect(requestBox.last?.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Nostr ") == true)
    }

    @Test("PushNotificationExtensionBridge sync, handoff pruning, and clearAll manage shared defaults cleanly")
    func extensionBridgeSyncAndClearAll() {
        let suiteName = "push-bridge-sync-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let privKey = Data(repeating: 0x11, count: 32)
        let recipientHex = String(repeating: "a", count: 64)
        let senderHex = String(repeating: "b", count: 64)
        let nowSec = Int(Date().timeIntervalSince1970)

        let sealed = PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
            [
                PushAuthenticatedHandoff(
                    id: "with-content",
                    recipientPubkeyHex: recipientHex,
                    senderPubkeyHex: senderHex,
                    peerID: "peer1",
                    rumorID: "r1",
                    rumorTimestamp: nowSec,
                    decryptedContent: "secret message",
                    storedAt: nowSec
                ),
                PushAuthenticatedHandoff(
                    id: "metadata-only",
                    recipientPubkeyHex: recipientHex,
                    senderPubkeyHex: senderHex,
                    peerID: "peer1",
                    rumorID: "r2",
                    rumorTimestamp: nowSec,
                    decryptedContent: nil,
                    storedAt: nowSec
                )
            ],
            nostrPrivateKey: privKey
        )
        #expect(sealed != nil)
        defaults.set(sealed, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: privKey,
            hideMessagePreviews: true,
            persistPrivateHistory: false,
            peerNames: ["aa": "Alice"],
            peerIDs: ["aa": "0123456789abcdef"],
            blockedPubkeys: ["bb"],
            mutedPubkeys: ["cc"],
            in: defaults
        )
        #expect(defaults.bool(forKey: PushNotificationExtensionBridge.hidePreviewsKey) == true)
        #expect(defaults.bool(forKey: PushNotificationExtensionBridge.persistHistoryKey) == false)
        // Contact names, peer IDs, blocklists, and mutes must be AEAD-sealed — never stored in plaintext.
        #expect(defaults.dictionary(forKey: PushNotificationExtensionBridge.peerNamesKey) == nil)
        #expect(defaults.dictionary(forKey: PushNotificationExtensionBridge.peerIDsKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.blockedPubkeysKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.mutedPubkeysKey) == nil)
        let sealedMetadata = defaults.data(forKey: PushNotificationExtensionBridge.sealedMetadataKey)
        #expect(sealedMetadata != nil)
        let openedMetadata = sealedMetadata.flatMap {
            NotificationServiceProcessor.openMetadata($0, nostrPrivateKey: privKey)
        }
        #expect(openedMetadata?.peerNames["aa"] == "Alice")
        #expect(openedMetadata?.peerIDs["aa"] == "0123456789abcdef")
        #expect(openedMetadata?.blockedPubkeys == ["bb"])
        #expect(openedMetadata?.mutedPubkeys == ["cc"])

        // Disabling persistPrivateHistory must prune content-bearing handoffs while keeping metadata-only handoffs.
        let pruned = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "with-content",
            expectedRecipientPubkeyHex: recipientHex,
            nostrPrivateKey: privKey,
            in: defaults
        )
        #expect(pruned == nil)
        let kept = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "metadata-only",
            expectedRecipientPubkeyHex: recipientHex,
            nostrPrivateKey: privKey,
            in: defaults
        )
        #expect(kept?.id == "metadata-only")

        PushNotificationExtensionBridge.clearAll(in: defaults)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.sealedMetadataKey) == nil)
        #expect(defaults.dictionary(forKey: PushNotificationExtensionBridge.peerNamesKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.blockedPubkeysKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.mutedPubkeysKey) == nil)
    }

    @Test @MainActor func syncExtensionBridgeIfAvailableUsesInjectedFavoritesBlocklistAndMutes() async throws {
        let localIdentity = try NostrIdentity.generate()
        let aliceIdentity = try NostrIdentity.generate()
        let bobIdentity = try NostrIdentity.generate()
        let charlieIdentity = try NostrIdentity.generate()
        let daveIdentity = try NostrIdentity.generate()

        let suiteName = "push-ext-sync-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PushWakeupSettings.setEnabled(true, in: defaults)
        let aliceNoiseKey = Data(repeating: 0xA1, count: 32)
        let bobNoiseKey = Data(repeating: 0xB2, count: 32)
        let alicePeerID = PeerID(hexData: aliceNoiseKey)
        let bobFingerprint = bobNoiseKey.sha256Fingerprint()
        let charliePeerID = PeerID(str: "0011223344556677")
        // A 64-hex contact muted from the inbox or the contact sheet is
        // stored under its SHA-256 key, not its raw peer ID.
        let daveNoiseKey = Data(repeating: 0xD4, count: 32)
        let davePeerID = PeerID(hexData: daveNoiseKey)

        _ = InboxMutedChats.toggle(alicePeerID.id, in: defaults)
        _ = InboxMutedChats.toggle(charliePeerID.id, in: defaults)
        _ = InboxMutedChats.toggle(daveNoiseKey.sha256Fingerprint(), in: defaults)

        let favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            aliceNoiseKey: .init(
                peerNoisePublicKey: aliceNoiseKey,
                peerNostrPublicKey: aliceIdentity.npub,
                peerNickname: "alice",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(),
                lastUpdated: Date()
            ),
            bobNoiseKey: .init(
                peerNoisePublicKey: bobNoiseKey,
                peerNostrPublicKey: bobIdentity.publicKeyHex.uppercased(),
                peerNickname: "bob",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(),
                lastUpdated: Date()
            )
        ]

        let stealthFlag = MutableFlag(false)
        let syncedPayloads = MutableBox<[PushWakeupService.ExtensionBridgeSyncPayload]>([])
        let service = PushWakeupService(
            keychain: PreviewKeychainManager(),
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                isStealthMode: { stealthFlag.value },
                performRequest: { req in
                    (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                currentNostrIdentity: { localIdentity },
                requestSystemPushRegistration: {},
                favorites: { favorites },
                blockedNostrPubkeys: { [String(repeating: "c", count: 64)] },
                syncExtensionBridge: { payload in
                    var current = syncedPayloads.value
                    current.append(payload)
                    syncedPayloads.value = current
                },
                now: { Date() }
            )
        )

        service.configureExtensionSyncProviders(
            blockedNostrPubkeys: { [String(repeating: "d", count: 64).uppercased()] },
            isFingerprintBlocked: { $0 == bobFingerprint },
            nostrKeyMapping: { [charliePeerID: charlieIdentity.publicKeyHex, davePeerID: daveIdentity.publicKeyHex] }
        )

        let payload = try #require(syncedPayloads.value.last)
        #expect(payload.nostrPrivateKey == localIdentity.privateKey)
        #expect(payload.peerNames[aliceIdentity.publicKeyHex.lowercased()] == "alice")
        #expect(payload.peerNames[bobIdentity.publicKeyHex.lowercased()] == "bob")
        #expect(payload.peerIDs[aliceIdentity.publicKeyHex.lowercased()] == alicePeerID.id)
        #expect(Set(payload.blockedPubkeys).contains(bobIdentity.publicKeyHex.lowercased()))
        #expect(Set(payload.blockedPubkeys).contains(String(repeating: "d", count: 64)))
        #expect(Set(payload.mutedPubkeys).contains(aliceIdentity.publicKeyHex.lowercased()))
        #expect(Set(payload.mutedPubkeys).contains(charlieIdentity.publicKeyHex.lowercased()))
        #expect(Set(payload.mutedPubkeys).contains(daveIdentity.publicKeyHex.lowercased()))

        // Stealth mode suppresses extension sync completely.
        let countBeforeStealth = syncedPayloads.value.count
        stealthFlag.value = true
        service.syncExtensionBridgeIfAvailable()
        #expect(syncedPayloads.value.count == countBeforeStealth)
    }

    @Test @MainActor func panicWipeWithoutLocationPermissionBootstrapsTorForUnregisterAndShutsDownAfter() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-panic-noloc-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-panic-arti-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let artiState = FakeArtiRuntimeState()
        let center = NotificationCenter()
        let torManager = artiState.makeManager(in: tempDir, notificationCenter: center)
        defaults.set(true, forKey: NetworkActivationService.torPreferenceKey)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>([Data(repeating: 0x01, count: 32)])
        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(.denied)
        let relayController = MockPushActivationRelayController()
        let proxyController = MockPushActivationProxyController()
        let reachability = MockPushReachabilityMonitor()
        let networkActivation = NetworkActivationService(
            storage: defaults,
            locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
            mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
            permissionProvider: { permissionSubject.value },
            mutualFavoritesProvider: { favoritesSubject.value },
            reachabilityMonitor: reachability,
            torController: torManager,
            relayController: relayController,
            proxyController: proxyController,
            notificationCenter: center
        )

        let keychain = PreviewKeychainManager()
        let defaultsBox = MutableBox(defaults)
        let activeIdentity = MutableBox<NostrIdentity?>(identity)
        let requestBox = RequestRecorder()
        let unregisterSentOverReadyTor = MutableFlag(false)
        let unregisterArrived = AsyncGate()

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: {
                    await MainActor.run { networkActivation.activationAllowed }
                },
                isTorEnabled: {
                    NetworkActivationService.persistedTorPreference(in: defaultsBox.value)
                },
                awaitTorReady: {
                    await torManager.awaitReady(timeout: TestConstants.settleTimeout)
                },
                awaitTorReadyForPanic: {
                    await PushWakeupService.Dependencies.awaitPanicTorReady(
                        timeout: TestConstants.settleTimeout,
                        isTorBootstrapActive: {
                            await MainActor.run { torManager.isReadyOrStarting || torManager.isAutoStartAllowed() }
                        },
                        awaitReady: { timeout in
                            await torManager.awaitReady(timeout: timeout)
                        }
                    )
                },
                withPanicTorSession: { work in
                    await PushWakeupService.Dependencies.runWithPanicTorSession(
                        beginHold: {
                            await MainActor.run {
                                networkActivation.beginTemporaryTorForPanicRevocation()
                            }
                        },
                        endHold: { holdID in
                            await MainActor.run {
                                networkActivation.endTemporaryTorForPanicRevocation(holdID)
                            }
                        },
                        work: work
                    )
                },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                performPanicRevocationRequest: { req, torEnabled in
                    guard torEnabled else { throw URLError(.networkConnectionLost) }
                    let torWasReady = await MainActor.run { torManager.isReady }
                    unregisterSentOverReadyTor.value = torWasReady
                    requestBox.record(req)
                    await unregisterArrived.open()
                    return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                currentNostrIdentity: { activeIdentity.value },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        // 1. Register push while a mutual favorite enables network without Location permission.
        networkActivation.start()
        try #require(torManager.isReadyOrStarting)
        try #require(await TestHelpers.waitUntil { torManager.isReady })
        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")
        #expect(requestBox.all.contains(where: { $0.url?.path == "/v1/register" }))

        // 2. Reproduce ChatViewModel.panicClearAllData(restartServices: true) ordering:
        //    prepare revocation -> stop network -> wipe favorites/keychain/push/Tor dir -> restart network -> dispatch.
        let plan = try #require(service.preparePanicRevocation())
        networkActivation.stopForPanic()
        favoritesSubject.send([])
        _ = keychain.deleteAllKeychainData()
        activeIdentity.value = nil
        service.wipeLocalStateForPanic()
        #expect(torManager.wipeStateDirectoryForPanic())
        networkActivation.start()

        #expect(!networkActivation.activationAllowed)
        #expect(!torManager.isAutoStartAllowed())
        let relayConnectsAtRestart = relayController.connectCount
        let torStartsBeforeDispatch = artiState.snapshot().startCalls

        service.dispatchPanicRevocation(plan)

        await unregisterArrived.wait()
        #expect(unregisterSentOverReadyTor.value)
        #expect(artiState.snapshot().startCalls > torStartsBeforeDispatch)
        #expect(!networkActivation.activationAllowed)
        #expect(relayController.connectCount == relayConnectsAtRestart)

        let unregReq = try #require(requestBox.all.first(where: { $0.url?.path == "/v1/unregister" }))
        let authHeader = try #require(unregReq.value(forHTTPHeaderField: "Authorization"))
        #expect(authHeader.hasPrefix("Nostr "))

        // 3. Once revocation finishes, the temporary Tor hold releases and shuts Tor back down.
        let torStoppedAfterRevocation = await TestHelpers.waitUntil {
            !torManager.isAutoStartAllowed() && !torManager.isReadyOrStarting && artiState.isRunning() == 0
        }
        #expect(torStoppedAfterRevocation)
        #expect(relayController.connectCount == relayConnectsAtRestart)
    }

    @Test @MainActor func panicWipeWithFailedWipeLeavesNetworkStoppedAndSkipsTorBootstrap() async throws {
        let identity = try NostrIdentity.generate()
        let suiteName = "push-panic-failed-wipe-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-panic-fail-arti-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let artiState = FakeArtiRuntimeState()
        let center = NotificationCenter()
        let torManager = artiState.makeManager(in: tempDir, notificationCenter: center)
        defaults.set(true, forKey: NetworkActivationService.torPreferenceKey)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>([Data(repeating: 0x02, count: 32)])
        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(.denied)
        let networkActivation = NetworkActivationService(
            storage: defaults,
            locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
            mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
            permissionProvider: { permissionSubject.value },
            mutualFavoritesProvider: { favoritesSubject.value },
            reachabilityMonitor: MockPushReachabilityMonitor(),
            torController: torManager,
            relayController: MockPushActivationRelayController(),
            proxyController: MockPushActivationProxyController(),
            notificationCenter: center
        )
        let keychain = PreviewKeychainManager()
        let defaultsBox = MutableBox(defaults)
        let requestBox = RequestRecorder()
        let sessionAttempted = AsyncGate()
        let awaitTorReadyCalled = MutableFlag(false)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: {
                    await MainActor.run { networkActivation.activationAllowed }
                },
                isTorEnabled: { NetworkActivationService.persistedTorPreference(in: defaultsBox.value) },
                awaitTorReady: { await torManager.awaitReady(timeout: TestConstants.settleTimeout) },
                awaitTorReadyForPanic: {
                    awaitTorReadyCalled.value = true
                    return await PushWakeupService.Dependencies.awaitPanicTorReady(
                        timeout: TestConstants.settleTimeout,
                        isTorBootstrapActive: {
                            await MainActor.run { torManager.isReadyOrStarting || torManager.isAutoStartAllowed() }
                        },
                        awaitReady: { timeout in
                            await torManager.awaitReady(timeout: timeout)
                        }
                    )
                },
                withPanicTorSession: { work in
                    await PushWakeupService.Dependencies.runWithPanicTorSession(
                        beginHold: {
                            let holdID = await MainActor.run {
                                networkActivation.beginTemporaryTorForPanicRevocation()
                            }
                            await sessionAttempted.open()
                            return holdID
                        },
                        endHold: { holdID in
                            await MainActor.run {
                                networkActivation.endTemporaryTorForPanicRevocation(holdID)
                            }
                        },
                        work: work
                    )
                },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                performPanicRevocationRequest: { req, torEnabled in
                    guard torEnabled else { throw URLError(.networkConnectionLost) }
                    requestBox.record(req)
                    return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        networkActivation.start()
        try #require(torManager.isReadyOrStarting)
        try #require(await TestHelpers.waitUntil { torManager.isReady })
        service.updateDeviceToken(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        await service.configure(enabled: true, gatewayURL: "https://push.bitchat.free")

        // Failed wipe stops network activation and does NOT call `networkActivation.start()`.
        let plan = try #require(service.preparePanicRevocation())
        networkActivation.stopForPanic()
        favoritesSubject.send([])
        service.wipeLocalStateForPanic()
        _ = torManager.wipeStateDirectoryForPanic()
        let startsBeforeDispatch = artiState.snapshot().startCalls

        service.dispatchPanicRevocation(plan)
        await sessionAttempted.wait()
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(!awaitTorReadyCalled.value)
        #expect(artiState.snapshot().startCalls == startsBeforeDispatch)
        #expect(!torManager.isAutoStartAllowed())
        #expect(!requestBox.all.contains(where: { $0.url?.path == "/v1/unregister" }))
    }

    @Test("Panic Tor wait uses full bootstrap timeout and keeps hold active until revocation finishes")
    func panicTorWaitUsesFullBootstrapTimeoutAndHoldsLeaseUntilRevocationCompletes() async {
        #expect(PushWakeupService.Dependencies.panicTorBootstrapTimeout == TorManager.defaultBootstrapTimeout)

        let holdActive = MutableFlag(false)
        let holdActiveDuringBootstrap = MutableFlag(false)
        let holdActiveDuringRevocation = MutableFlag(false)
        let observedTimeout = MutableBox<TimeInterval?>(nil)
        let bootstrapStarted = AsyncGate()
        let allowBootstrapFinish = AsyncGate()
        let expectedHoldID = UUID()
        let releasedHoldID = MutableBox<UUID?>(nil)

        let sessionTask = Task {
            await PushWakeupService.Dependencies.runWithPanicTorSession(
                beginHold: {
                    holdActive.value = true
                    return expectedHoldID
                },
                endHold: { holdID in
                    releasedHoldID.value = holdID
                    holdActive.value = false
                },
                work: {
                    let ready = await PushWakeupService.Dependencies.awaitPanicTorReady(
                        isTorBootstrapActive: { holdActive.value },
                        awaitReady: { timeout in
                            observedTimeout.value = timeout
                            holdActiveDuringBootstrap.value = holdActive.value
                            await bootstrapStarted.open()
                            await allowBootstrapFinish.wait()
                            return true
                        }
                    )
                    #expect(ready)
                    holdActiveDuringRevocation.value = holdActive.value
                }
            )
        }

        await bootstrapStarted.wait()
        // While cold bootstrap is still running, the temporary hold must remain active.
        #expect(holdActive.value)
        #expect(releasedHoldID.value == nil)
        #expect(observedTimeout.value == TorManager.defaultBootstrapTimeout)

        await allowBootstrapFinish.open()
        await sessionTask.value

        #expect(holdActiveDuringBootstrap.value)
        #expect(holdActiveDuringRevocation.value)
        #expect(releasedHoldID.value == expectedHoldID)
        #expect(!holdActive.value)

        // When no hold is acquired (failed wipe, offline, or direct mode), work is skipped immediately.
        let skippedWorkCalled = MutableFlag(false)
        await PushWakeupService.Dependencies.runWithPanicTorSession(
            beginHold: { nil },
            endHold: { _ in Issue.record("endHold must not run when beginHold returns nil") },
            work: { skippedWorkCalled.value = true }
        )
        #expect(!skippedWorkCalled.value)

        // Direct awaitPanicTorReady short-circuits when Tor is neither starting nor auto-start allowed.
        let directAwaitCalled = MutableFlag(false)
        let readyWhenInactive = await PushWakeupService.Dependencies.awaitPanicTorReady(
            isTorBootstrapActive: { false },
            awaitReady: { _ in
                directAwaitCalled.value = true
                return true
            }
        )
        #expect(!readyWhenInactive)
        #expect(!directAwaitCalled.value)
    }

    @MainActor
    @Test("unregisterFromGateway rechecks activation after Tor readiness before issuing HTTP")
    func unregisterFromGatewayAbortsWhenActivationClosesWhileAwaitingTor() async throws {
        let suiteName = "PushWakeupServiceTests.unregisterPostWaitFence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        let requestBox = RequestRecorder()
        let networkAllowed = MutableFlag(true)

        let service = PushWakeupService(
            keychain: keychain,
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { networkAllowed.value },
                isTorEnabled: { true },
                awaitTorReady: {
                    networkAllowed.value = false
                    return true
                },
                isStealthMode: { false },
                performRequest: { req in
                    requestBox.record(req)
                    return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                currentNostrIdentity: { identity },
                requestSystemPushRegistration: {},
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )

        service.updateDeviceToken(Data([0xAA, 0xBB, 0xCC, 0xDD]))
        await service.unregisterFromGateway(gatewayURL: "https://push.bitchat.free", identity: identity)

        #expect(requestBox.all.isEmpty)
    }

    @Test func drainAuthenticatedHandoffContentsStripsPlaintextWhilePreservingDurableRoutes() throws {
        let identityA = try NostrIdentity.generate()
        let identityB = try NostrIdentity.generate()
        let sender = try NostrIdentity.generate()
        let suiteName = "push-drain-all-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let nowSec = Int(now.timeIntervalSince1970)
        let expired = PushAuthenticatedHandoff(
            id: "expired-1",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "r-exp",
            rumorTimestamp: nowSec - 10_000,
            decryptedContent: "old",
            storedAt: nowSec - (24 * 60 * 60 + 60),
            embeddedMessageID: "m-exp",
            isBitChatEmbedded: true,
            isLegacyV2: true,
            isGroupMessage: false
        )
        let fresh1 = PushAuthenticatedHandoff(
            id: "fresh-1",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "r-1",
            rumorTimestamp: nowSec - 10,
            decryptedContent: "first",
            storedAt: nowSec - 10,
            embeddedMessageID: "m-1",
            isBitChatEmbedded: true,
            isLegacyV2: true,
            isGroupMessage: false
        )
        let fresh2 = PushAuthenticatedHandoff(
            id: "fresh-2",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "r-2",
            rumorTimestamp: nowSec,
            decryptedContent: "second",
            storedAt: nowSec,
            embeddedMessageID: "m-2",
            isBitChatEmbedded: true,
            isLegacyV2: false,
            isGroupMessage: false
        )
        let metadataOnly = PushAuthenticatedHandoff(
            id: "meta-only-3",
            recipientPubkeyHex: identityA.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "r-3",
            rumorTimestamp: nowSec,
            decryptedContent: nil,
            storedAt: nowSec,
            embeddedMessageID: "m-3",
            isBitChatEmbedded: true,
            isLegacyV2: true,
            isGroupMessage: false
        )
        let wrongRecipientEntry = PushAuthenticatedHandoff(
            id: "other-recipient",
            recipientPubkeyHex: identityB.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "r-other",
            rumorTimestamp: nowSec,
            decryptedContent: "for B",
            storedAt: nowSec
        )
        let sealed = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [expired, fresh1, fresh2, metadataOnly, wrongRecipientEntry],
                nostrPrivateKey: identityA.privateKey
            )
        )
        defaults.set(sealed, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        // First drain returns only content-bearing entries for identityA.
        let drained = PushNotificationExtensionBridge.drainAuthenticatedHandoffContents(
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(drained.map(\.id) == ["fresh-1", "fresh-2"])
        #expect(drained.map(\.decryptedContent) == ["first", "second"])

        // Second drain returns empty because plaintext was stripped from every drained entry.
        let secondDrain = PushNotificationExtensionBridge.drainAuthenticatedHandoffContents(
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        )
        #expect(secondDrain.isEmpty)

        // Expired entry was pruned, while drained and metadata-only routes remain consumable on tap.
        #expect(PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "expired-1",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        ) == nil)
        let route1 = try #require(PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "fresh-1",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        ))
        #expect(route1.decryptedContent == nil)
        #expect(route1.senderPubkeyHex == sender.publicKeyHex)
        #expect(route1.embeddedMessageID == "m-1")
        #expect(route1.isBitChatEmbedded == true)

        let routeMeta = try #require(PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: "meta-only-3",
            expectedRecipientPubkeyHex: identityA.publicKeyHex,
            nostrPrivateKey: identityA.privateKey,
            now: now,
            in: defaults
        ))
        #expect(routeMeta.decryptedContent == nil)
        #expect(routeMeta.embeddedMessageID == "m-3")
    }

    @Test @MainActor func tappingBitChatPushImmediatelyShowsBurstPreservesWireModeAndDeduplicatesRelayReplay() throws {
        let sender = try NostrIdentity.generate()
        let otherSender = try NostrIdentity.generate()
        let suiteName = "push-bitchat-tap-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let localIdentity = try #require(try idBridge.getCurrentNostrIdentity())

        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)
        defaults.set(true, forKey: NotificationServiceProcessor.persistHistoryKey)

        let now = Date()
        let msg1Time = now.addingTimeInterval(-20)
        let msg2Time = now.addingTimeInterval(-5)
        let otherTime = now.addingTimeInterval(-10)

        // Process 3 real BitChat gift wraps through NotificationServiceProcessor (simulating NSE).
        func deliverThroughNSE(
            content text: String,
            messageID: String,
            from fromIdentity: NostrIdentity,
            wireMode: NostrPeerWireMode,
            at timestamp: Date
        ) throws -> String {
            let embedded = try #require(
                NostrEmbeddedBitChat.encodePMForNostr(
                    content: text,
                    messageID: messageID,
                    recipientPeerID: PeerID(str: "0102030405060708"),
                    senderPeerID: PeerID(str: "0807060504030201"),
                    timestamp: timestamp
                )
            )
            let wrap = try NostrProtocol.createPrivateMessage(
                content: embedded,
                recipientPubkey: localIdentity.publicKeyHex,
                senderIdentity: fromIdentity,
                peerWireMode: wireMode,
                rumorCreatedAt: timestamp
            )
            let notifContent = UNMutableNotificationContent()
            notifContent.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
            _ = try #require(
                NotificationServiceProcessor.process(
                    content: notifContent,
                    sharedDefaults: defaults,
                    recipientPrivateKey: localIdentity.privateKey,
                    now: now
                )
            )
            return try #require(notifContent.userInfo["bitchat_handoff_id"] as? String)
        }

        _ = try deliverThroughNSE(
            content: "First message in burst",
            messageID: "lulu-msg-1",
            from: sender,
            wireMode: .bitchatLegacyV2,
            at: msg1Time
        )
        let tappedHandoffID = try deliverThroughNSE(
            content: "Second message in burst",
            messageID: "lulu-msg-2",
            from: sender,
            wireMode: .bitchatLegacyV2,
            at: msg2Time
        )
        _ = try deliverThroughNSE(
            content: "Message from another friend",
            messageID: "bob-msg-1",
            from: otherSender,
            wireMode: .bitchatNIP44v2,
            at: otherTime
        )

        let runtime = makeIsolatedPushRuntime(defaults: defaults, idBridge: idBridge, now: now)
        runtime.chatViewModel.setAppActive(true)
        let landingTokenBefore = runtime.conversations.privateLandingRequestToken

        // Tapping notification #2 BEFORE start() or relay connection immediately opens
        // sender's chat with BOTH messages and marks the other sender unread with their message.
        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": tappedHandoffID
            ],
            isRemote: true
        )

        let expectedPeerID = PeerID(nostr_: sender.publicKeyHex)
        let otherPeerID = PeerID(nostr_: otherSender.publicKeyHex)
        #expect(runtime.appChromeModel.requestedRootTab == .chats)
        #expect(runtime.conversations.selectedPrivatePeerID == expectedPeerID)
        #expect(runtime.conversations.privateLandingRequestToken > landingTokenBefore)
        #expect(runtime.chatViewModel.privateMessages(for: expectedPeerID).map(\.id) == ["lulu-msg-1", "lulu-msg-2"])
        #expect(runtime.chatViewModel.privateMessages(for: expectedPeerID).map(\.content) == [
            "First message in burst",
            "Second message in burst"
        ])
        #expect(runtime.conversations.activeSessionUnreadAnchor?.firstUnreadMessageID == "lulu-msg-1")
        #expect(!runtime.conversations.unreadConversations.contains(.directPeer(expectedPeerID)))

        // Sibling message from otherSender is immediately visible in their thread and marked unread.
        #expect(runtime.chatViewModel.privateMessages(for: otherPeerID).map(\.id) == ["bob-msg-1"])
        #expect(runtime.conversations.unreadConversations.contains(.directPeer(otherPeerID)))

        // Wire modes must remain BitChat (never corrupted to .standardNIP17Plaintext).
        #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: sender.publicKeyHex) == .bitchatLegacyV2)
        #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: otherSender.publicKeyHex) == .bitchatNIP44v2)

        // When relays later replay the exact same PrivateMessagePacket, no duplicate bubble is inserted.
        let replayedPM = PrivateMessagePacket(messageID: "lulu-msg-2", content: "Second message in burst")
        let replayedPayload = NoisePayload(type: .privateMessage, data: try #require(replayedPM.encode()))
        runtime.chatViewModel.privateConversationCoordinator.handlePrivateMessage(
            replayedPayload,
            senderPubkey: sender.publicKeyHex,
            convKey: expectedPeerID,
            id: localIdentity,
            messageTimestamp: msg2Time,
            isGeohashDM: false
        )
        #expect(runtime.chatViewModel.privateMessages(for: expectedPeerID).map(\.id) == ["lulu-msg-1", "lulu-msg-2"])
    }

    @Test @MainActor func coldLaunchDrainBeforeNotificationResponseStillRoutesToTappedChat() throws {
        let sender = try NostrIdentity.generate()
        let otherSender = try NostrIdentity.generate()
        let suiteName = "push-cold-race-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let localIdentity = try #require(try idBridge.getCurrentNostrIdentity())

        let now = Date()
        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)
        defaults.set(true, forKey: NotificationServiceProcessor.persistHistoryKey)

        func sealPush(from fromIdentity: NostrIdentity, messageID: String, text: String) throws -> String {
            let embedded = try #require(
                NostrEmbeddedBitChat.encodePMForNostr(
                    content: text,
                    messageID: messageID,
                    recipientPeerID: PeerID(str: "0102030405060708"),
                    senderPeerID: PeerID(str: "0807060504030201"),
                    timestamp: now
                )
            )
            let wrap = try NostrProtocol.createPrivateMessage(
                content: embedded,
                recipientPubkey: localIdentity.publicKeyHex,
                senderIdentity: fromIdentity,
                rumorCreatedAt: now
            )
            let notifContent = UNMutableNotificationContent()
            notifContent.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
            _ = try #require(
                NotificationServiceProcessor.process(
                    content: notifContent,
                    sharedDefaults: defaults,
                    recipientPrivateKey: localIdentity.privateKey,
                    now: now
                )
            )
            return try #require(notifContent.userInfo["bitchat_handoff_id"] as? String)
        }

        let handoffID = try sealPush(from: sender, messageID: "cold-msg-1", text: "Cold launch message")
        let laterRestartHandoffID = try sealPush(from: otherSender, messageID: "later-msg-2", text: "Unread across restart")

        let runtime = makeIsolatedPushRuntime(defaults: defaults, idBridge: idBridge, now: now)
        // 1. Cold launch: start() drains App Group handoff contents BEFORE iOS calls didReceive.
        runtime.start()

        let expectedPeerID = PeerID(nostr_: sender.publicKeyHex)
        let otherPeerID = PeerID(nostr_: otherSender.publicKeyHex)
        #expect(runtime.chatViewModel.privateMessages(for: expectedPeerID).map(\.id) == ["cold-msg-1"])
        #expect(runtime.chatViewModel.privateMessages(for: otherPeerID).map(\.id) == ["later-msg-2"])
        #expect(runtime.conversations.unreadConversations.contains(.directPeer(expectedPeerID)))
        #expect(runtime.conversations.unreadConversations.contains(.directPeer(otherPeerID)))
        #expect(runtime.conversations.selectedPrivatePeerID == nil)

        // Same-launch notification tap consumes the preserved metadata-only route and opens sender.
        let landingTokenBefore = runtime.conversations.privateLandingRequestToken
        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": handoffID
            ],
            isRemote: true
        )
        #expect(runtime.appChromeModel.requestedRootTab == .chats)
        #expect(runtime.conversations.selectedPrivatePeerID == expectedPeerID)
        #expect(runtime.conversations.activeSessionUnreadAnchor?.firstUnreadMessageID == "cold-msg-1")
        #expect(!runtime.conversations.unreadConversations.contains(.directPeer(expectedPeerID)))
        #expect(runtime.conversations.privateLandingRequestToken > landingTokenBefore)

        // 2. Simulate iOS terminating the app while otherSender's notification stays unread
        //    in Notification Center: a brand-new AppRuntime (zero in-memory state) still
        //    resolves otherSender's durable sealed metadata-only route on tap.
        let restartedRuntime = makeIsolatedPushRuntime(defaults: defaults, idBridge: idBridge, now: now)
        let restartedLandingBefore = restartedRuntime.conversations.privateLandingRequestToken
        restartedRuntime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": laterRestartHandoffID
            ],
            isRemote: true
        )

        #expect(restartedRuntime.appChromeModel.requestedRootTab == .chats)
        #expect(restartedRuntime.conversations.selectedPrivatePeerID == otherPeerID)
        #expect(restartedRuntime.conversations.privateLandingRequestToken > restartedLandingBefore)
    }

    @Test @MainActor func tappingGroupPushRoutesToChatsTabWithoutOpeningDirectDM() throws {
        let sender = try NostrIdentity.generate()
        let suiteName = "push-group-tap-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let localIdentity = try #require(try idBridge.getCurrentNostrIdentity())

        let now = Date()
        let groupHandoff = PushAuthenticatedHandoff(
            id: "group-handoff-1",
            recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "group-rumor-1",
            rumorTimestamp: Int(now.timeIntervalSince1970),
            decryptedContent: nil,
            storedAt: Int(now.timeIntervalSince1970),
            embeddedMessageID: nil,
            isBitChatEmbedded: true,
            isLegacyV2: true,
            isGroupMessage: true
        )
        let sealed = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [groupHandoff],
                nostrPrivateKey: localIdentity.privateKey
            )
        )
        defaults.set(sealed, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        let runtime = makeIsolatedPushRuntime(defaults: defaults, idBridge: idBridge, now: now)
        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": "group-handoff-1"
            ],
            isRemote: true
        )

        #expect(runtime.appChromeModel.requestedRootTab == .chats)
        #expect(runtime.conversations.selectedPrivatePeerID == nil)
    }

    @Test @MainActor func standardNIP17PushPreservesRawWhitespaceAndEmptyIDHandoffAnchorsUnreadDivider() async throws {
        let sender = try NostrIdentity.generate()
        let legacySender = try NostrIdentity.generate()
        let suiteName = "push-raw-content-and-anchor-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let localIdentity = try #require(try idBridge.getCurrentNostrIdentity())
        let now = Date()

        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)
        defaults.set(true, forKey: NotificationServiceProcessor.persistHistoryKey)

        // 1. Standard NIP-17 DM with leading indentation and trailing newline preserves rawContent
        //    in fullContent / push handoff while trimming the lock-screen banner preview.
        let indentedCode = "  func greet() {\n    print(\"hi\")\n  }\n"
        let nip17Wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: indentedCode,
            recipientPubkey: localIdentity.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: now
        )
        let notifContent = UNMutableNotificationContent()
        notifContent.userInfo = ["event_id": nip17Wrap.id, "gw": ["p": nip17Wrap.pubkey, "c": nip17Wrap.content]]
        let decrypted = try #require(
            NotificationServiceProcessor.process(
                content: notifContent,
                sharedDefaults: defaults,
                recipientPrivateKey: localIdentity.privateKey,
                now: now
            )
        )
        #expect(decrypted.fullContent == indentedCode)
        #expect(notifContent.body == "func greet() {     print(\"hi\")   }")
        let nip17HandoffID = try #require(notifContent.userInfo["bitchat_handoff_id"] as? String)

        let runtime = makeIsolatedPushRuntime(defaults: defaults, idBridge: idBridge, now: now)
        runtime.chatViewModel.setAppActive(true)
        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": nip17HandoffID
            ],
            isRemote: true
        )

        let senderPeerID = PeerID(nostr_: sender.publicKeyHex)
        #expect(runtime.chatViewModel.privateMessages(for: senderPeerID).map(\.content) == [indentedCode])

        // Relay replay deduplicates by canonical rumorID and leaves the raw content intact.
        await runtime.chatViewModel.nostrCoordinator.inbound.processNostrMessage(nip17Wrap)
        #expect(runtime.chatViewModel.privateMessages(for: senderPeerID).map(\.content) == [indentedCode])

        // 2. Standard NIP-17 handoff (`isBitChatEmbedded == false`) ignores any stray `embeddedMessageID`
        //    in `openPush` so `recordSessionUnreadAnchor` does not pull the unread divider back onto
        //    an earlier already-viewed NIP-17 message (which has no BitChat READ receipt).
        let firstRumorID = try #require(decrypted.rumorID)
        runtime.conversations.setSelectedPrivatePeer(nil)
        let secondNIP17Handoff = PushAuthenticatedHandoff(
            id: "nip17-second-handoff",
            recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "second-nip17-rumor",
            rumorTimestamp: Int(now.timeIntervalSince1970) + 5,
            decryptedContent: "Second standard NIP-17 message",
            storedAt: Int(now.timeIntervalSince1970) + 5,
            embeddedMessageID: firstRumorID,
            isBitChatEmbedded: false
        )
        #expect(secondNIP17Handoff.preferredMessageID == "second-nip17-rumor")
        let embeddedHandoff = PushAuthenticatedHandoff(
            id: "embedded-precedence-check",
            recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "outer-rumor-id",
            rumorTimestamp: Int(now.timeIntervalSince1970),
            decryptedContent: nil,
            storedAt: Int(now.timeIntervalSince1970),
            embeddedMessageID: "embedded-tlv-id",
            isBitChatEmbedded: true
        )
        #expect(embeddedHandoff.preferredMessageID == "embedded-tlv-id")
        let embeddedFallbackHandoff = PushAuthenticatedHandoff(
            id: "embedded-fallback-check",
            recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex,
            peerID: nil,
            rumorID: "outer-rumor-id",
            rumorTimestamp: Int(now.timeIntervalSince1970),
            decryptedContent: nil,
            storedAt: Int(now.timeIntervalSince1970),
            embeddedMessageID: "",
            isBitChatEmbedded: true
        )
        #expect(embeddedFallbackHandoff.preferredMessageID == "outer-rumor-id")
        let sealedSecond = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [secondNIP17Handoff],
                nostrPrivateKey: localIdentity.privateKey
            )
        )
        defaults.set(sealedSecond, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": "nip17-second-handoff"
            ],
            isRemote: true
        )
        #expect(runtime.conversations.activeSessionUnreadAnchor?.conversationID == .directPeer(senderPeerID))
        #expect(runtime.conversations.activeSessionUnreadAnchor?.firstUnreadMessageID == "second-nip17-rumor")

        // 3. Pre-upgrade sealed handoff with empty rumorID + empty embeddedMessageID generates one
        //    fallback message ID and records activeSessionUnreadAnchor on that exact inserted message.
        let legacyHandoff = PushAuthenticatedHandoff(
            id: "legacy-empty-ids-1",
            recipientPubkeyHex: localIdentity.publicKeyHex,
            senderPubkeyHex: legacySender.publicKeyHex,
            peerID: nil,
            rumorID: "",
            rumorTimestamp: Int(now.timeIntervalSince1970),
            decryptedContent: "Legacy push message with empty IDs",
            storedAt: Int(now.timeIntervalSince1970),
            embeddedMessageID: "",
            isBitChatEmbedded: true,
            isLegacyV2: false
        )
        #expect(legacyHandoff.preferredMessageID == nil)
        let sealedLegacy = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [legacyHandoff],
                nostrPrivateKey: localIdentity.privateKey
            )
        )
        defaults.set(sealedLegacy, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        runtime.handleNotificationResponse(
            identifier: UUID().uuidString,
            userInfo: [
                "bitchat_wakeup": true,
                "bitchat_handoff_id": "legacy-empty-ids-1"
            ],
            isRemote: true
        )

        let legacyPeerID = PeerID(nostr_: legacySender.publicKeyHex)
        let inserted = try #require(runtime.chatViewModel.privateMessages(for: legacyPeerID).first)
        #expect(!inserted.id.isEmpty)
        #expect(runtime.conversations.activeSessionUnreadAnchor?.conversationID == .directPeer(legacyPeerID))
        #expect(runtime.conversations.activeSessionUnreadAnchor?.firstUnreadMessageID == inserted.id)
    }

    @MainActor
    private func makeIsolatedPushRuntime(
        defaults: UserDefaults,
        idBridge: NostrIdentityBridge,
        now: Date? = nil
    ) -> AppRuntime {
        let locationManager = LocationChannelManager(storage: defaults)
        var deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: {},
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {},
            startGeohashPresence: {},
            activationAllowedPublisher: { Just(true).eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { Just(false).eraseToAnyPublisher() },
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            clearDeliveredNotifications: { _ in },
            activationAllowed: { true },
            userTorEnabled: { false },
            disconnectNostrRelays: {},
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            configurePushExtensionSyncProviders: { _, _, _, _ in },
            refreshPushRegistrationIfNeeded: {},
            addCrewInviteFavorite: { _, _, _ in },
            hasLinkedDevices: { false },
            syncPendingCashuWithMints: {},
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in true }
        )
        deps.torIsReady = { false }
        deps.notificationCenter = NotificationCenter()
        deps.shouldRequestNotificationsAtStart = { false }
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}
        deps.consumePushAuthenticatedHandoff = { id, expectedRecipient, nostrPrivateKey in
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: id,
                expectedRecipientPubkeyHex: expectedRecipient,
                nostrPrivateKey: nostrPrivateKey,
                now: now ?? Date(),
                in: defaults
            )
        }
        deps.drainPushAuthenticatedHandoffs = { expectedRecipient, nostrPrivateKey in
            PushNotificationExtensionBridge.drainAuthenticatedHandoffContents(
                expectedRecipientPubkeyHex: expectedRecipient,
                nostrPrivateKey: nostrPrivateKey,
                now: now ?? Date(),
                in: defaults
            )
        }
        return AppRuntime(
            keychain: MockKeychain(),
            idBridge: idBridge,
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )
    }
}

private final class FakeArtiRuntimeState: @unchecked Sendable {
    /// Keep synthetic lifecycle events local to one activation service. This
    /// fixture tests ordering, so use the suite's normal scheduling budget
    /// for the fake runtime and its callers, including under simulator load.
    @MainActor
    func makeManager(in directory: URL, notificationCenter: NotificationCenter) -> TorManager {
        TorManager(
            runtime: ArtiRuntime(
                start: { path, _ in self.start(at: path) },
                stop: { self.stop() },
                isRunning: { self.isRunning() },
                bootstrapProgress: { self.progress() },
                bootstrapSummary: { "" },
                probeSocks: { _ in self.isRunning() != 0 },
                dataDirectoryURL: { directory },
                bootstrapTimeout: TestConstants.settleTimeout,
                socksProbeTimeout: TestConstants.settleTimeout,
                pollIntervalNanoseconds: 5_000_000,
                stopPollIntervalNanoseconds: 5_000_000
            ),
            notificationCenter: notificationCenter
        )
    }

    private let lock = NSLock()
    private var running = false
    private var startCount = 0

    func start(at _: String) -> Int32 {
        lock.withLock {
            startCount += 1
            running = true
            return 0
        }
    }

    func stop() -> Int32 {
        lock.withLock {
            let was = running
            running = false
            return was ? 0 : -1
        }
    }

    func isRunning() -> Int32 {
        lock.withLock { running ? 1 : 0 }
    }

    func progress() -> Int32 {
        lock.withLock { running ? 100 : 0 }
    }

    func snapshot() -> (startCalls: Int, running: Bool) {
        lock.withLock { (startCount, running) }
    }
}

@MainActor
private final class MockPushReachabilityMonitor: NetworkReachabilityMonitoring {
    var isReachable: Bool { true }
    var reachabilityPublisher: AnyPublisher<Bool, Never> { Empty().eraseToAnyPublisher() }
    var pathDidChangePublisher: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
    func start() {}
    func stop() {}
}

@MainActor
private final class MockPushActivationRelayController: NetworkActivationRelayControlling {
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    func connect() { connectCount += 1 }
    func disconnect() { disconnectCount += 1 }
    func resetForPanicWipe() {}
    func resetForNetworkRecovery() { connectCount += 1 }
    func recoverFailedRelays() {}
}

private final class MockPushActivationProxyController: NetworkActivationProxyControlling {
    private(set) var proxyModes: [Bool] = []
    func setProxyMode(useTor: Bool) { proxyModes.append(useTor) }
    func rebuild() {}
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
