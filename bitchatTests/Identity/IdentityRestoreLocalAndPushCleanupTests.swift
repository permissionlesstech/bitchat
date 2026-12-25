//
// IdentityRestoreLocalAndPushCleanupTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("Identity Restore Local Drafts, Inbox Prefs, History Timers & Push Cleanup Tests")
@MainActor
struct IdentityRestoreLocalAndPushCleanupTests {

    @Test("Everyday Mode identity replacement fences NSE generation, purges pending push handoffs and event IDs, clears OS notifications, and syncs Persona B metadata while preserving state on same-identity reload")
    func everydayModeIdentityReplacementFencesExtensionPurgesHandoffsAndClearsNotifications() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-restore-push-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let lockURL = tempDir.appendingPathComponent("nse.lock")

            let appGroupSuite = "restore-push-appgroup-\(UUID().uuidString)"
            let appGroupDefaults = try #require(UserDefaults(suiteName: appGroupSuite))
            appGroupDefaults.removePersistentDomain(forName: appGroupSuite)
            defer { appGroupDefaults.removePersistentDomain(forName: appGroupSuite) }

            let mainSuite = "restore-push-main-\(UUID().uuidString)"
            let mainDefaults = try #require(UserDefaults(suiteName: mainSuite))
            mainDefaults.removePersistentDomain(forName: mainSuite)
            defer { mainDefaults.removePersistentDomain(forName: mainSuite) }

            // Configure Everyday Mode (persistPrivateHistory == true) with Push Wakeup enabled.
            PushWakeupSettings.setEnabled(true, in: mainDefaults)
            PushWakeupSettings.setGatewayURL("https://push.bitchat.free", in: mainDefaults)

            let keychain = PreviewKeychainManager()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let senderIdentity = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            var callOrder: [String] = []
            var fencedCount = 0
            var clearedNotificationsCount = 0

            let pushService = PushWakeupService(
                keychain: keychain,
                defaults: mainDefaults,
                dependencies: .init(
                    isNetworkActivationAllowed: { false },
                    isTorEnabled: { true },
                    awaitTorReady: { false },
                    isStealthMode: { false },
                    performRequest: { req in
                        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                        return (Data(), resp)
                    },
                    currentNostrIdentity: { try? idBridge.getCurrentNostrIdentity() },
                    requestSystemPushRegistration: {},
                    favorites: { [:] },
                    blockedNostrPubkeys: { [] },
                    syncExtensionBridge: { payload in
                        callOrder.append("syncBridge")
                        PushNotificationExtensionBridge.sync(
                            nostrPrivateKey: payload.nostrPrivateKey,
                            hideMessagePreviews: payload.hideMessagePreviews,
                            persistPrivateHistory: payload.persistPrivateHistory,
                            peerNames: payload.peerNames,
                            peerIDs: payload.peerIDs,
                            blockedPubkeys: payload.blockedPubkeys,
                            mutedPubkeys: payload.mutedPubkeys,
                            in: appGroupDefaults,
                            lockFileURL: lockURL
                        )
                    },
                    now: { Date() }
                )
            )

            var notificationDependencies = NotificationService.Dependencies.noop
            notificationDependencies.removeAllDelivered = {
                clearedNotificationsCount += 1
                callOrder.append("clearNotifications")
            }

            let conversations = ConversationStore()
            let transport = MockTransport()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: mainDefaults),
                userDefaults: mainDefaults,
                notificationService: NotificationService(
                    isRunningTestsProvider: { false },
                    dependencies: notificationDependencies
                ),
                panicMediaWipe: {},
                panicNotificationOperations: PanicNotificationOperations(
                    fenceExtension: {
                        fencedCount += 1
                        callOrder.append("fenceExtension")
                        PushNotificationExtensionBridge.clearAll(
                            in: appGroupDefaults,
                            lockFileURL: lockURL
                        )
                    },
                    clear: {}
                )
            )

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                pushWakeupService: pushService,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            // Seed Persona A decrypted push handoff, delivered event IDs, and seen event IDs in App Group defaults.
            let handoffA = PushAuthenticatedHandoff(
                id: "handoff-persona-a-1",
                recipientPubkeyHex: identityA.publicKeyHex,
                senderPubkeyHex: senderIdentity.publicKeyHex,
                peerID: "0123456789abcdef",
                rumorID: "rumor-persona-a-1",
                rumorTimestamp: Int(Date().timeIntervalSince1970),
                decryptedContent: "secret message for Persona A",
                storedAt: Int(Date().timeIntervalSince1970)
            )
            let sealedHandoffs = try #require(
                PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                    [handoffA],
                    nostrPrivateKey: identityA.privateKey
                )
            )
            appGroupDefaults.set(sealedHandoffs, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)
            appGroupDefaults.set(["ev-delivered-a"], forKey: PushNotificationExtensionBridge.deliveredEventIDsKey)
            appGroupDefaults.set(["ev-seen-a"], forKey: PushNotificationExtensionBridge.seenEventIDsKey)

            let initialGeneration = NotificationServiceProcessor.currentPanicGeneration(
                in: appGroupDefaults,
                lockFileURL: lockURL
            )

            // 1. Same-identity reload preserves NSE generation, pending handoffs, event IDs, and OS notifications.
            callOrder.removeAll()
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(fencedCount == 0)
            #expect(clearedNotificationsCount == 0)
            #expect(
                NotificationServiceProcessor.currentPanicGeneration(
                    in: appGroupDefaults,
                    lockFileURL: lockURL
                ) == initialGeneration
            )
            #expect(appGroupDefaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) != nil)
            #expect(appGroupDefaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == ["ev-delivered-a"])
            #expect(appGroupDefaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == ["ev-seen-a"])

            // 2. Identity replacement fences NSE BEFORE clearing OS notifications and BEFORE syncing Persona B's bridge state.
            callOrder.removeAll()
            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(fencedCount == 1)
            #expect(clearedNotificationsCount == 1)
            if let fenceIdx = callOrder.firstIndex(of: "fenceExtension"),
               let clearIdx = callOrder.firstIndex(of: "clearNotifications"),
               let syncIdx = callOrder.firstIndex(of: "syncBridge") {
                #expect(fenceIdx < clearIdx)
                #expect(clearIdx < syncIdx)
            } else {
                Issue.record("Expected fenceExtension -> clearNotifications -> syncBridge order, got \(callOrder)")
            }

            let advancedGeneration = NotificationServiceProcessor.currentPanicGeneration(
                in: appGroupDefaults,
                lockFileURL: lockURL
            )
            #expect(advancedGeneration > initialGeneration)
            #expect(appGroupDefaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
            #expect(appGroupDefaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
            #expect(appGroupDefaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == nil)

            // Push Wakeup toggle stays enabled and Persona B's bridge metadata is synced cleanly.
            #expect(PushWakeupSettings.isEnabled(in: mainDefaults))
            #expect(appGroupDefaults.bool(forKey: PushNotificationExtensionBridge.persistHistoryKey))
            #expect(appGroupDefaults.data(forKey: PushNotificationExtensionBridge.sealedMetadataKey) != nil)
        }
    }

    @Test("Composer drafts, inbox pins/mutes, buffered public messages, lifecycle state, staged share content, and trailing history timers clear on identity replacement and survive same-identity reload")
    func localUIStateShareHandoffsAndHistoryTimersClearOnlyOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let previousDrafts = ComposerDraftStore.replaceAllForTesting()
            defer {
                _ = ComposerDraftStore.replaceAllForTesting(previousDrafts)
                InboxPinnedChats.clear()
                InboxMutedChats.clear()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let mainSuite = "restore-local-ui-\(UUID().uuidString)"
            let mainDefaults = try #require(UserDefaults(suiteName: mainSuite))
            mainDefaults.removePersistentDomain(forName: mainSuite)
            defer { mainDefaults.removePersistentDomain(forName: mainSuite) }

            let shareSuite = "restore-share-handoff-\(UUID().uuidString)"
            let shareDefaults = try #require(UserDefaults(suiteName: shareSuite))
            shareDefaults.removePersistentDomain(forName: shareSuite)
            defer { shareDefaults.removePersistentDomain(forName: shareSuite) }

            let conversations = ConversationStore()
            let transport = MockTransport()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: mainDefaults),
                userDefaults: mainDefaults,
                panicMediaWipe: {},
                panicNotificationOperations: PanicNotificationOperations(
                    fenceExtension: {},
                    clear: {}
                )
            )

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            // 1. Seed ComposerDraftStore + live ComposerDraftModel text & reply target (plus an unbound draft to verify scoping).
            let draftModel = ComposerDraftModel()
            model.bindComposerDraft(draftModel)
            let unboundDraftModel = ComposerDraftModel()
            unboundDraftModel.replaceText("unrelated-window-draft")
            ComposerDraftStore.save("persona-a-saved-dm-draft", for: .privateChat(stableID: "fp-persona-a"), scope: draftModel.id)
            draftModel.replaceText("persona-a-live-typed-draft")
            draftModel.setReplyTarget(
                MessageReplyTarget(messageID: "reply-a-1", sender: "Alice", content: "secret")
            )

            // 2. Seed InboxPinnedChats & InboxMutedChats (standard defaults, cleared by the defer above).
            InboxPinnedChats.clear()
            InboxMutedChats.clear()
            InboxPinnedChats.toggle("pin-persona-a")
            InboxMutedChats.toggle("mute-persona-a")

            // 3. Seed buffered publicMessagePipeline batch & autocomplete state.
            let bufferedPublicMsg = BitchatMessage(
                id: "pub-buffered-persona-a",
                sender: "MeshNeighbor",
                content: "pre-restore-public-batch",
                timestamp: Date(),
                isRelay: false
            )
            vm.publicMessagePipeline.enqueue(bufferedPublicMsg, to: ConversationID(channelID: .mesh))
            #expect(vm.publicMessagePipeline.containsMessage(withID: "pub-buffered-persona-a"))
            vm.autocompleteSuggestions = ["@personaAContact"]
            vm.showAutocomplete = true

            // 4. Seed SharedContentStore + SharedContentImportModel pending share-extension payload.
            let sharedStore = SharedContentStore(
                defaults: shareDefaults,
                keyStore: InMemorySharedContentKeyStore()
            )
            let sharedImportModel = SharedContentImportModel(store: sharedStore)
            model.bindSharedContentImport(sharedImportModel)
            try sharedStore.stage(.text("persona-a-shared-secret"))
            _ = sharedImportModel.refresh(destination: .mesh)
            #expect(sharedStore.pending() != nil)
            #expect(sharedImportModel.offer != nil)

            // 5. Seed active read-receipt state + live historyPersistTask & expirationSweepTask.
            vm.markReadReceiptSent("rr-history-trigger")
            let preExistingHistoryTask = Task<Void, Never> { @MainActor in
                _ = try? await Task.sleep(for: .seconds(TestConstants.longTimeout))
            }
            let preExistingSweepTask = Task<Void, Never> { @MainActor in
                _ = try? await Task.sleep(for: .seconds(TestConstants.longTimeout))
            }
            defer {
                preExistingHistoryTask.cancel()
                preExistingSweepTask.cancel()
            }
            vm.historyPersistTask = preExistingHistoryTask
            vm.expirationSweepTask = preExistingSweepTask

            // Same-identity reload preserves drafts, pins, mutes, buffered messages, staged shares, and timers.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(ComposerDraftStore.load(.privateChat(stableID: "fp-persona-a"), scope: draftModel.id) == "persona-a-saved-dm-draft")
            #expect(draftModel.messageText == "persona-a-live-typed-draft")
            #expect(draftModel.replyTarget != nil)
            #expect(InboxPinnedChats.isPinned("pin-persona-a"))
            #expect(InboxMutedChats.isMuted("mute-persona-a"))
            #expect(vm.publicMessagePipeline.containsMessage(withID: "pub-buffered-persona-a"))
            #expect(sharedStore.pending() != nil)
            #expect(sharedImportModel.offer != nil)
            #expect(!preExistingHistoryTask.isCancelled)
            #expect(!preExistingSweepTask.isCancelled)

            // Different-identity restore clears drafts (saved + live), pins, mutes, buffered public messages,
            // autocomplete state, staged share payloads, and cancels both pre-existing and trailing history timers.
            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(ComposerDraftStore.load(.privateChat(stableID: "fp-persona-a"), scope: draftModel.id).isEmpty)
            #expect(draftModel.messageText.isEmpty)
            #expect(draftModel.replyTarget == nil)
            #expect(unboundDraftModel.messageText == "unrelated-window-draft")
            #expect(InboxPinnedChats.pinnedKeys().isEmpty)
            #expect(InboxMutedChats.mutedKeys().isEmpty)
            #expect(!vm.publicMessagePipeline.containsMessage(withID: "pub-buffered-persona-a"))
            vm.publicMessagePipeline.flushIfNeeded()
            #expect(conversations.conversationsByID[ConversationID(channelID: .mesh)]?.messages.isEmpty != false)
            #expect(vm.autocompleteSuggestions.isEmpty)
            #expect(!vm.showAutocomplete)
            #expect(sharedStore.pending() == nil)
            #expect(sharedImportModel.offer == nil)
            #expect(preExistingHistoryTask.isCancelled)
            #expect(preExistingSweepTask.isCancelled)
            #expect(vm.historyPersistTask == nil)
            #expect(vm.expirationSweepTask == nil)
        }
    }

    @Test("Stealth or RAM-only identity replacement with Push Wakeup disabled fences NSE and preserves 5-minute ephemeral share retention policy")
    func stealthOrRamOnlyIdentityReplacementPreservesEphemeralShareRetentionPolicy() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-restore-stealth-share-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let lockURL = tempDir.appendingPathComponent("nse.lock")

            let appGroupSuite = "restore-stealth-appgroup-\(UUID().uuidString)"
            let appGroupDefaults = try #require(UserDefaults(suiteName: appGroupSuite))
            appGroupDefaults.removePersistentDomain(forName: appGroupSuite)
            defer { appGroupDefaults.removePersistentDomain(forName: appGroupSuite) }

            let mainSuite = "restore-stealth-main-\(UUID().uuidString)"
            let mainDefaults = try #require(UserDefaults(suiteName: mainSuite))
            mainDefaults.removePersistentDomain(forName: mainSuite)
            defer { mainDefaults.removePersistentDomain(forName: mainSuite) }

            // Configure Stealth Mode (`persistPrivateHistory == false`) with Push Wakeup disabled.
            PrivacyModeSettings.setMode(.stealth, in: mainDefaults)
            PushWakeupSettings.setEnabled(false, in: mainDefaults)
            PushNotificationExtensionBridge.syncPersistPrivateHistory(
                false,
                in: appGroupDefaults,
                lockFileURL: lockURL
            )

            let appGroupShareStore = SharedContentStore(
                defaults: appGroupDefaults,
                keyStore: InMemorySharedContentKeyStore()
            )
            #expect(appGroupShareStore.isEphemeralPrivacyModeActive)
            #expect(appGroupShareStore.effectiveRetentionSeconds == SharedContentPayload.ephemeralRetentionSeconds)

            let keychain = PreviewKeychainManager()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            var bridgeSyncCount = 0
            let pushService = PushWakeupService(
                keychain: keychain,
                defaults: mainDefaults,
                dependencies: .init(
                    isNetworkActivationAllowed: { false },
                    isTorEnabled: { true },
                    awaitTorReady: { false },
                    isStealthMode: { true },
                    performRequest: { req in
                        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                        return (Data(), resp)
                    },
                    currentNostrIdentity: { try? idBridge.getCurrentNostrIdentity() },
                    requestSystemPushRegistration: {},
                    favorites: { [:] },
                    blockedNostrPubkeys: { [] },
                    syncExtensionBridge: { _ in
                        bridgeSyncCount += 1
                    },
                    now: { Date() }
                )
            )

            let conversations = ConversationStore()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: mainDefaults),
                userDefaults: mainDefaults,
                panicMediaWipe: {},
                panicNotificationOperations: PanicNotificationOperations(
                    fenceExtension: {
                        PushNotificationExtensionBridge.clearAll(
                            in: appGroupDefaults,
                            lockFileURL: lockURL
                        )
                    },
                    clear: {},
                    syncPersistPrivateHistory: { persist in
                        PushNotificationExtensionBridge.syncPersistPrivateHistory(
                            persist,
                            in: appGroupDefaults,
                            lockFileURL: lockURL
                        )
                    }
                )
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                pushWakeupService: pushService,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            appGroupDefaults.set(Data([0x01, 0x02]), forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            // PushWakeupService.syncExtensionBridgeIfAvailable() returns early in Stealth Mode,
            // yet NSE handoffs are wiped AND the 5-minute ephemeral share-retention policy survives.
            #expect(bridgeSyncCount == 0)
            #expect(appGroupDefaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
            #expect(appGroupDefaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) as? Bool == false)
            #expect(appGroupShareStore.isEphemeralPrivacyModeActive)
            #expect(appGroupShareStore.effectiveRetentionSeconds == SharedContentPayload.ephemeralRetentionSeconds)
        }
    }
}
