//
// ContentComposerAutocorrectTests.swift
// bitchatTests
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct ContentComposerAutocorrectTests {
    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "ContentComposerAutocorrectTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test(arguments: ["", "hello world", "hey @al ", "hey @al\n", "#u4 ", "try #apple", "swift#u4"])
    func autocorrectionEnabledForProse(_ draft: String) {
        #expect(!ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test(arguments: ["", "hello world", "meet at the station", "hey @al "])
    func autocorrectionForcedOffInPrivacyMode(_ draft: String) {
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft, isPrivacyAutocorrectionDisabled: true))
    }

    @Test
    func privacyModePolicyDisablesAutocorrectionInStealthAndRAMOnly() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let center = NotificationCenter()

        // Default Everyday Mode with history persistence keeps autocorrection enabled.
        #expect(!PrivacyModeSettings.shouldDisableKeyboardAutocorrection(in: defaults))

        // Everyday Mode with global RAM-only history disables autocorrection.
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        #expect(PrivacyModeSettings.shouldDisableKeyboardAutocorrection(in: defaults))

        // Re-enabling history in Everyday Mode restores autocorrection.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: center)
        #expect(!PrivacyModeSettings.shouldDisableKeyboardAutocorrection(in: defaults))

        // Stealth Mode always disables autocorrection, even if persistHistoryKey is toggled.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        #expect(PrivacyModeSettings.shouldDisableKeyboardAutocorrection(in: defaults))

        // Panic wipe from Stealth Mode preserves Stealth posture and keeps autocorrection off.
        PrivacyModeSettings.resetForPanic(in: defaults, notificationCenter: center)
        #expect(PrivacyModeSettings.shouldDisableKeyboardAutocorrection(in: defaults))

        // Switching back to Everyday Mode re-enables autocorrection.
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        #expect(!PrivacyModeSettings.shouldDisableKeyboardAutocorrection(in: defaults))
    }

    @Test
    func privateConversationModelInvalidatesRAMOnlyAutocorrectionOnPrivacyAndTimerChanges() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (defaults, suiteName) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let center = NotificationCenter()
            let keychain = MockKeychain()
            let conversations = ConversationStore()
            let peerIdentityStore = PeerIdentityStore()
            let locationManager = LocationChannelManager(storage: defaults)
            let locationModel = LocationChannelsModel(manager: locationManager)
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: keychain),
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationManager: locationManager,
                userDefaults: defaults,
                readReceiptsDefaults: defaults,
                panicMediaWipe: {}
            )
            let model = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: conversations,
                locationChannelsModel: locationModel,
                peerIdentityStore: peerIdentityStore,
                notificationCenter: center
            )
            let peerID = PeerID(str: "0123456789abcdef")

            #expect(model.allowsEncryptedMediaDiskCache(for: peerID))

            // Switching to Stealth Mode invalidates settingsRevision and disables disk-backed privacy state.
            let revisionBeforeStealth = model.settingsRevision
            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
            #expect(await TestHelpers.waitUntil {
                model.settingsRevision != revisionBeforeStealth
            })
            #expect(!model.allowsEncryptedMediaDiskCache(for: peerID))

            // Switching back to Everyday Mode invalidates settingsRevision so open composers re-enable autocorrection.
            let revisionBeforeEveryday = model.settingsRevision
            PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
            #expect(await TestHelpers.waitUntil {
                model.settingsRevision != revisionBeforeEveryday
            })
            #expect(model.allowsEncryptedMediaDiskCache(for: peerID))

            // Per-chat RAM-only timer disables autocorrection for that chat even in Everyday Mode.
            model.setDisappearingTimer(.ephemeral, for: peerID)
            #expect(!model.allowsEncryptedMediaDiskCache(for: peerID))

            model.setDisappearingTimer(.off, for: peerID)
            #expect(model.allowsEncryptedMediaDiskCache(for: peerID))
        }
    }

    @Test(arguments: ["/nick alice", "  /nick qwerty"])
    func autocorrectionDisabledForEntireSlashCommand(_ draft: String) {
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test(arguments: ["hey @", "hey @al", "hey @alice#1abc", "#", "try #u4", "#U4PR"])
    func autocorrectionDisabledWhileTypingLiteralTokens(_ draft: String) {
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test(arguments: ["👋 @alice after", "location #u4pr after"])
    func autocorrectionFollowsCaretInsideDraft(_ draft: String) throws {
        let beforeProse = try #require(draft.lastIndex(of: " "))
        let insideToken = draft.index(before: beforeProse)
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft, at: insideToken))
        #expect(!ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test @MainActor
    func commandReplacementMovesCaretAndSendingClearsIt() {
        guard #available(iOS 18.0, macOS 15.0, *) else { return }
        let draft = ComposerDraftModel()
        draft.replaceText("/ni")

        draft.replaceText("/nick ")
        #expect(draft.textSelection == .init(insertionPoint: draft.messageText.endIndex))

        #expect(draft.takeMessageToSend() == "/nick")
        #expect(draft.textSelection == nil)
    }
}
