//
// PTTPreferencesReactivityAndIsolationTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Observation
import Testing
@testable import bitchat

@Suite("PTTPreferences Reactivity & Store Isolation Tests", .serialized)
@MainActor
struct PTTPreferencesReactivityAndIsolationTests {

    private func makeModel() -> (
        model: PrivateConversationModel,
        vm: ChatViewModel,
        conversations: ConversationStore,
        transport: MockTransport,
        cleanup: () -> Void
    ) {
        let keychain = MockKeychain()
        let conversations = ConversationStore()
        let peerIdentityStore = PeerIdentityStore()
        let suiteName = "ptt-prefs-reactivity-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let locationManager = LocationChannelManager(storage: storage)
        let locationModel = LocationChannelsModel(manager: locationManager)
        let transport = MockTransport()
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            conversations: conversations,
            peerIdentityStore: peerIdentityStore,
            locationManager: locationManager,
            userDefaults: storage,
            panicMediaWipe: {}
        )
        let model = PrivateConversationModel(
            chatViewModel: vm,
            conversations: conversations,
            locationChannelsModel: locationModel,
            peerIdentityStore: peerIdentityStore
        )
        return (model, vm, conversations, transport, {
            storage.removePersistentDomain(forName: suiteName)
        })
    }

    @Test("PTTPreferences synchronizes policyRevision, toggles, and stealth mode synchronously on the same MainActor turn")
    func pttPreferencesSyncsNotificationsSynchronouslyOnMainActor() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let defaults = UserDefaults.standard
            let prevLive = defaults.object(forKey: PTTSettings.liveVoiceEnabledKey)
            let prevTones = defaults.object(forKey: PTTSettings.toneCuesEnabledKey)
            let prevPublic = defaults.object(forKey: PTTSettings.publicAutoPlayEnabledKey)
            let prevPolicies = defaults.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey)
            let prevMuted = PTTSettings.isAutoListenMuted
            let prevPrivacyMode = PrivacyModeSettings.mode
            defer {
                if let prevLive { defaults.set(prevLive, forKey: PTTSettings.liveVoiceEnabledKey) }
                else { defaults.removeObject(forKey: PTTSettings.liveVoiceEnabledKey) }
                if let prevTones { defaults.set(prevTones, forKey: PTTSettings.toneCuesEnabledKey) }
                else { defaults.removeObject(forKey: PTTSettings.toneCuesEnabledKey) }
                if let prevPublic { defaults.set(prevPublic, forKey: PTTSettings.publicAutoPlayEnabledKey) }
                else { defaults.removeObject(forKey: PTTSettings.publicAutoPlayEnabledKey) }
                if let prevPolicies { defaults.set(prevPolicies, forKey: PTTSettings.chatAutoListenPoliciesKey) }
                else { defaults.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey) }
                PTTSettings.isAutoListenMuted = prevMuted
                PrivacyModeSettings.mode = prevPrivacyMode
            }

            defaults.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            PrivacyModeSettings.mode = .everyday

            let (model, vm, _, _, cleanup) = makeModel()
            defer { cleanup() }

            // 1. Direct PTTSettings policy write & clear update PTTPreferences.shared.policyRevision
            // synchronously without awaiting a deferred Task hop.
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let stablePeerID = PeerID(hexData: noiseKey)
            let fingerprint = noiseKey.sha256Fingerprint()

            let rev0 = PTTPreferences.shared.policyRevision
            PTTSettings.setChatAutoListenPolicy(.never, for: fingerprint)
            #expect(PTTPreferences.shared.policyRevision == rev0 + 1)
            #expect(model.autoListenPolicy(for: stablePeerID) == .never)

            // 2. deleteInboxConversation updates PTTPreferences.shared.policyRevision synchronously.
            let revBeforeDelete = PTTPreferences.shared.policyRevision
            vm.deleteInboxConversation(peerID: stablePeerID, pinKey: fingerprint, isGroup: false)
            #expect(PTTPreferences.shared.policyRevision == revBeforeDelete + 1)
            #expect(model.autoListenPolicy(for: stablePeerID) == .automatic)

            // 3. leaveGroup updates PTTPreferences.shared.policyRevision synchronously.
            let creator = GroupMember(
                fingerprint: Data(repeating: 0xAA, count: 32).hexEncodedString(),
                signingKey: Data(repeating: 0xBB, count: 32),
                nickname: "me"
            )
            let group = try #require(vm.groupStore.createGroup(named: "SyncOps", creator: creator))
            model.setAutoListenPolicy(.always, for: group.peerID)
            let revBeforeLeave = PTTPreferences.shared.policyRevision
            _ = model.leaveGroup(peerID: group.peerID)
            #expect(PTTPreferences.shared.policyRevision == revBeforeLeave + 1)
            #expect(model.autoListenPolicy(for: group.peerID) == .automatic)

            // 4. PrivacyModeSettings transition to .stealth synchronously forces publicAutoPlayEnabled false,
            // and PTTSettings.reset() synchronously resets liveVoiceEnabled and policyRevision.
            PTTPreferences.shared.setLiveVoiceEnabled(true)
            PTTPreferences.shared.setPublicAutoPlayEnabled(true)
            #expect(PTTPreferences.shared.liveVoiceEnabled)
            #expect(PTTPreferences.shared.publicAutoPlayEnabled)

            PrivacyModeSettings.mode = .stealth
            #expect(!PTTPreferences.shared.publicAutoPlayEnabled)

            PTTSettings.setChatAutoListenPolicy(.never, for: fingerprint)
            let revBeforeReset = PTTPreferences.shared.policyRevision
            PTTSettings.reset()
            #expect(!PTTPreferences.shared.liveVoiceEnabled)
            #expect(PTTPreferences.shared.policyRevision == revBeforeReset + 1)
        }
    }

    @Test("PrivateConversationModel invalidates @Observable autoListenPolicy, autoListenPolicyKey, and isMuted when async Nostr routes or peer state settle")
    func observableInvalidationWhenAsyncRouteOrPeerStateSettles() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let previousPolicies = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey)
            let previousMuted = InboxMutedChats.mutedKeys()
            UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            InboxMutedChats.clear()
            defer {
                InboxMutedChats.clear()
                for key in previousMuted {
                    InboxMutedChats.toggle(key)
                }
                if let previousPolicies {
                    UserDefaults.standard.set(previousPolicies, forKey: PTTSettings.chatAutoListenPoliciesKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
                }
            }

            let (model, vm, _, _, cleanup) = makeModel()
            defer { cleanup() }

            // Simulate cold launch before NostrPeerRouteStore.loadFromDiskAsync() finishes:
            // policy (.never) and mute are stored under the contact's canonical SHA-256 fingerprint,
            // while the open chat is keyed by the 16-hex short ID.
            let routeKey = TestHelpers.generateRandomData(length: 32)
            let shortPeerID = PeerID(publicKey: routeKey)
            let routeFP = routeKey.sha256Fingerprint()
            PTTSettings.setChatAutoListenPolicy(.never, for: routeFP)
            InboxMutedChats.toggle(routeFP)

            let keyChanges = ObservationCounter()
            let policyChanges = ObservationCounter()
            let muteChanges = ObservationCounter()

            let initialKey = withObservationTracking {
                model.autoListenPolicyKey(for: shortPeerID)
            } onChange: {
                keyChanges.increment()
            }
            let initialPolicy = withObservationTracking {
                model.autoListenPolicy(for: shortPeerID)
            } onChange: {
                policyChanges.increment()
            }
            let initialMuted = withObservationTracking {
                model.isMuted(for: shortPeerID)
            } onChange: {
                muteChanges.increment()
            }

            #expect(initialKey == shortPeerID.id)
            #expect(initialPolicy == .automatic)
            #expect(!initialMuted)

            // Route store finishes loading/upserting the route, publishing `$routes` -> `refreshSelectedConversation()`.
            let remoteNostr = try NostrIdentity.generate()
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: routeKey,
                nostrPubkey: remoteNostr.publicKeyHex,
                nickname: "ColdLaunchPeer"
            )

            let invalidated = await TestHelpers.waitUntil(
                { keyChanges.value > 0 && policyChanges.value > 0 && muteChanges.value > 0 },
                timeout: TestConstants.settleTimeout
            )
            #expect(invalidated)
            #expect(keyChanges.value == 1)
            #expect(policyChanges.value == 1)
            #expect(muteChanges.value == 1)
            #expect(model.autoListenPolicyKey(for: shortPeerID) == routeFP)
            #expect(model.autoListenPolicy(for: shortPeerID) == .never)
        }
    }

    @Test("PTTSettings posts store-scoped notifications for custom UserDefaults without mutating or invalidating PTTPreferences.shared")
    func storeScopedNotificationsDoNotPolluteSharedPreferences() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "ptt-isolated-store-\(UUID().uuidString)"
            let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
            isolatedDefaults.removePersistentDomain(forName: suiteName)
            defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

            let sharedLiveBefore = PTTPreferences.shared.liveVoiceEnabled
            let sharedRevisionBefore = PTTPreferences.shared.policyRevision

            var observedStores: [ObjectIdentifier] = []
            let token = NotificationCenter.default.addObserver(
                forName: PTTSettings.liveVoiceDidChangeNotification,
                object: isolatedDefaults,
                queue: .main
            ) { notification in
                guard let storeID = (notification.object as? UserDefaults).map(ObjectIdentifier.init) else {
                    return
                }
                MainActor.assumeIsolated {
                    observedStores.append(storeID)
                }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            PTTSettings.setLiveVoiceEnabled(true, in: isolatedDefaults)
            PTTSettings.setChatAutoListenPolicy(.never, for: "isolated-fp", in: isolatedDefaults)
            PTTSettings.clearChatAutoListenPolicies(forKeys: ["isolated-fp"], in: isolatedDefaults)
            PTTSettings.reset(in: isolatedDefaults)

            #expect(observedStores.count == 4)
            #expect(observedStores.allSatisfy { $0 == ObjectIdentifier(isolatedDefaults) })
            #expect(PTTPreferences.shared.liveVoiceEnabled == sharedLiveBefore)
            #expect(PTTPreferences.shared.policyRevision == sharedRevisionBefore)
        }
    }

    @Test("Isolated PTTPreferences(defaults:) scopes PrivateConversationModel, ChatLiveVoiceCoordinator, group leave, and inbox delete away from UserDefaults.standard")
    func isolatedPTTPreferencesScopesViewsPlaybackAndLifecycleCleanups() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let previousStandardPolicies = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey)
            let previousStandardLive = UserDefaults.standard.object(forKey: PTTSettings.liveVoiceEnabledKey)
            let previousMuted = PTTSettings.isAutoListenMuted
            UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            UserDefaults.standard.set(false, forKey: PTTSettings.liveVoiceEnabledKey)
            PTTSettings.isAutoListenMuted = false
            defer {
                if let previousStandardPolicies {
                    UserDefaults.standard.set(previousStandardPolicies, forKey: PTTSettings.chatAutoListenPoliciesKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
                }
                if let previousStandardLive {
                    UserDefaults.standard.set(previousStandardLive, forKey: PTTSettings.liveVoiceEnabledKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: PTTSettings.liveVoiceEnabledKey)
                }
                PTTSettings.isAutoListenMuted = previousMuted
            }

            let suiteName = "ptt-di-suite-\(UUID().uuidString)"
            let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
            isolatedDefaults.removePersistentDomain(forName: suiteName)
            defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

            let isolatedPrefs = PTTPreferences(userDefaults: isolatedDefaults)
            let keychain = MockKeychain()
            let conversations = ConversationStore()
            let peerIdentityStore = PeerIdentityStore()
            let transport = MockTransport()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: keychain),
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationManager: LocationChannelManager(storage: isolatedDefaults),
                userDefaults: isolatedDefaults,
                panicMediaWipe: {}
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                pttPreferences: isolatedPrefs
            )

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let stablePeerID = PeerID(hexData: noiseKey)
            let fingerprint = noiseKey.sha256Fingerprint()
            transport.peerFingerprints[shortPeerID] = fingerprint

            // Enable live voice only in `isolatedDefaults` (global `UserDefaults.standard` stays false!).
            isolatedPrefs.setLiveVoiceEnabled(true)
            #expect(isolatedPrefs.liveVoiceEnabled)
            #expect(!PTTSettings.liveVoiceEnabled)

            var burstPlayerRequests = 0
            vm.liveVoiceCoordinator.isForegroundAppActive = { true }
            vm.liveVoiceCoordinator.makeBurstPlayer = {
                burstPlayerRequests += 1
                return nil
            }
            vm.selectedPrivateChatPeer = shortPeerID

            // With `.automatic` in `isolatedDefaults` and `liveVoiceEnabled == true` in `isolatedDefaults`,
            // inbound DM burst requests a speaker player even though `UserDefaults.standard` has live voice OFF.
            let burst1 = Data(repeating: 0x11, count: VoiceBurstPacket.burstIDSize)
            let start1 = try #require(VoiceBurstPacket(burstID: burst1, seq: 0, kind: .start(codec: .aacLC16kMono)))
            let cancel1 = try #require(VoiceBurstPacket(burstID: burst1, seq: 1, kind: .canceled))
            vm.liveVoiceCoordinator.handleVoiceFramePayload(from: shortPeerID, payload: start1.encode(), timestamp: Date())
            vm.liveVoiceCoordinator.handleVoiceFramePayload(from: shortPeerID, payload: cancel1.encode(), timestamp: Date())
            #expect(burstPlayerRequests == 1)

            // Setting `.never` via `model` writes exclusively to `isolatedDefaults` and blocks inbound speaker playback.
            model.setAutoListenPolicy(.never, for: stablePeerID)
            #expect(UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) == nil)
            #expect(PTTSettings.chatAutoListenPolicy(for: fingerprint, in: isolatedDefaults) == .never)

            let burst2 = Data(repeating: 0x22, count: VoiceBurstPacket.burstIDSize)
            let start2 = try #require(VoiceBurstPacket(burstID: burst2, seq: 0, kind: .start(codec: .aacLC16kMono)))
            let cancel2 = try #require(VoiceBurstPacket(burstID: burst2, seq: 1, kind: .canceled))
            vm.liveVoiceCoordinator.handleVoiceFramePayload(from: shortPeerID, payload: start2.encode(), timestamp: Date())
            vm.liveVoiceCoordinator.handleVoiceFramePayload(from: shortPeerID, payload: cancel2.encode(), timestamp: Date())
            #expect(burstPlayerRequests == 1)

            // Seed a sentinel policy in `UserDefaults.standard` and confirm `deleteInboxConversation` and
            // `leaveGroup` on the isolated model clear `isolatedDefaults` without touching `UserDefaults.standard`.
            PTTSettings.setChatAutoListenPolicy(.always, for: fingerprint, in: .standard)
            let isolatedRevBeforeDelete = isolatedPrefs.policyRevision
            vm.deleteInboxConversation(peerID: stablePeerID, pinKey: fingerprint, isGroup: false)
            #expect(isolatedPrefs.policyRevision == isolatedRevBeforeDelete + 1)
            #expect(model.autoListenPolicy(for: stablePeerID) == .automatic)
            #expect(PTTSettings.chatAutoListenPolicy(for: fingerprint, in: .standard) == .always)

            let creator = GroupMember(
                fingerprint: Data(repeating: 0xCC, count: 32).hexEncodedString(),
                signingKey: Data(repeating: 0xDD, count: 32),
                nickname: "me"
            )
            let group = try #require(vm.groupStore.createGroup(named: "IsolatedCrew", creator: creator))
            PTTSettings.setChatAutoListenPolicy(.always, for: group.peerID.id, in: .standard)
            model.setAutoListenPolicy(.never, for: group.peerID)
            #expect(PTTSettings.chatAutoListenPolicy(for: group.peerID.id, in: isolatedDefaults) == .never)

            let isolatedRevBeforeLeave = isolatedPrefs.policyRevision
            _ = model.leaveGroup(peerID: group.peerID)
            #expect(isolatedPrefs.policyRevision == isolatedRevBeforeLeave + 1)
            #expect(model.autoListenPolicy(for: group.peerID) == .automatic)
            #expect(PTTSettings.chatAutoListenPolicy(for: group.peerID.id, in: .standard) == .always)
        }
    }
}
