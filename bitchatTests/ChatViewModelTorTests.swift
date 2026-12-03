//
// ChatViewModelTorTests.swift
// bitchatTests
//
// Tests for ChatViewModel+Tor.swift Tor lifecycle notification handlers.
//

import Testing
import Foundation
@testable import bitchat

// MARK: - Test Helpers

@MainActor
private func makeTestableViewModel() -> (viewModel: ChatViewModel, transport: MockTransport) {
    let keychain = MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let transport = MockTransport()
    let defaults = UserDefaults(suiteName: "ChatViewModelTorTests.ud.\(UUID().uuidString)")!
    let locDefaults = UserDefaults(suiteName: "ChatViewModelTorTests.loc.\(UUID().uuidString)")!

    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: transport,
        locationManager: LocationChannelManager(storage: locDefaults),
        userDefaults: defaults,
        panicMediaWipe: {}
    )

    return (viewModel, transport)
}

// MARK: - Tor Notification Handler Tests

struct ChatViewModelTorTests {

    // MARK: - handleTorWillStart Tests

    @Test @MainActor
    func handleTorWillStart_whenEnforced_setsAnnouncedFlag() async {
        let (viewModel, _) = makeTestableViewModel()

        // Precondition: flag should start false
        #expect(!viewModel.torStatusAnnounced)

        // Action: simulate Tor starting notification
        viewModel.handleTorWillStart()

        // Wait for Task to complete
        let settled = await TestHelpers.waitUntil({ viewModel.torStatusAnnounced })

        // Assert: flag should be set (torEnforced is true in tests)
        #expect(settled)
        #expect(viewModel.torStatusAnnounced)
    }

    @Test @MainActor
    func handleTorWillStart_whenAlreadyAnnounced_doesNotDuplicate() async {
        let (viewModel, _) = makeTestableViewModel()

        // Setup: pre-set the flag
        viewModel.torStatusAnnounced = true

        // Switch to a geohash channel so messages would be visible
        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        viewModel.switchLocationChannel(to: channel)
        _ = await TestHelpers.waitUntil({ viewModel.activeChannel == channel })

        let initialMessageCount = viewModel.messages.count

        // Action: call handler again
        viewModel.handleTorWillStart()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Assert: no new message added (flag was already true)
        #expect(viewModel.messages.count == initialMessageCount)
    }

    // MARK: - handleTorWillRestart Tests

    @Test @MainActor
    func handleTorWillRestart_setsPendingFlag() async {
        let (viewModel, _) = makeTestableViewModel()

        // Precondition
        #expect(!viewModel.torRestartPending)

        // Action
        viewModel.handleTorWillRestart()
        let settled = await TestHelpers.waitUntil({ viewModel.torRestartPending })

        // Assert
        #expect(settled)
        #expect(viewModel.torRestartPending)
    }

    @Test @MainActor
    func handleTorWillRestart_setsFlag_regardlessOfChannel() async {
        let (viewModel, _) = makeTestableViewModel()

        // Action: call handler (works regardless of channel)
        viewModel.handleTorWillRestart()
        let settled = await TestHelpers.waitUntil({ viewModel.torRestartPending })

        // Assert: flag should be set
        #expect(settled)
        #expect(viewModel.torRestartPending)
    }

    // MARK: - handleTorDidBecomeReady Tests

    @Test @MainActor
    func handleTorDidBecomeReady_afterRestart_clearsPendingFlag() async {
        let (viewModel, _) = makeTestableViewModel()

        // Setup: simulate restart pending state
        viewModel.torRestartPending = true

        // Action
        viewModel.handleTorDidBecomeReady()
        let settled = await TestHelpers.waitUntil({ !viewModel.torRestartPending })

        // Assert: should clear pending flag
        #expect(settled)
        #expect(!viewModel.torRestartPending)
    }

    @Test @MainActor
    func handleTorDidBecomeReady_initialStart_setsAnnouncedFlag() async {
        let (viewModel, _) = makeTestableViewModel()

        // Setup: not restarting, but initial ready not announced yet
        viewModel.torRestartPending = false
        viewModel.torInitialReadyAnnounced = false

        // Action
        viewModel.handleTorDidBecomeReady()
        let settled = await TestHelpers.waitUntil({ viewModel.torInitialReadyAnnounced })

        // Assert: should set flag (torEnforced is true in tests)
        #expect(settled)
        #expect(viewModel.torInitialReadyAnnounced)
    }

    @Test @MainActor
    func handleTorDidBecomeReady_alreadyAnnounced_noDuplicate() async {
        let (viewModel, _) = makeTestableViewModel()

        // Setup: already announced initial ready
        viewModel.torRestartPending = false
        viewModel.torInitialReadyAnnounced = true
        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        viewModel.switchLocationChannel(to: channel)
        _ = await TestHelpers.waitUntil({ viewModel.activeChannel == channel })

        let initialMessageCount = viewModel.messages.count

        // Action
        viewModel.handleTorDidBecomeReady()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Assert: no new message
        #expect(viewModel.messages.count == initialMessageCount)
    }

    // MARK: - handleTorPreferenceChanged Tests

    @Test @MainActor
    func handleTorPreferenceChanged_resetsAllFlags() async {
        let (viewModel, _) = makeTestableViewModel()

        // Setup: set all flags
        viewModel.torStatusAnnounced = true
        viewModel.torInitialReadyAnnounced = true
        viewModel.torRestartPending = true
        viewModel.torBlocked = true

        // Action
        viewModel.handleTorPreferenceChanged()
        let settled = await TestHelpers.waitUntil({
            !viewModel.torStatusAnnounced
                && !viewModel.torInitialReadyAnnounced
                && !viewModel.torRestartPending
                && !viewModel.torBlocked
        })

        // Assert: all flags reset — torBlocked drives the connectivity
        // banner; toggling tor off must not leave a stale "tor can't
        // connect" line for a network nobody is waiting on.
        #expect(settled)
        #expect(!viewModel.torStatusAnnounced)
        #expect(!viewModel.torInitialReadyAnnounced)
        #expect(!viewModel.torRestartPending)
        #expect(!viewModel.torBlocked)
    }

    @Test @MainActor
    func handleTorDidBecomeReady_clearsBlockedBanner() async {
        let (viewModel, _) = makeTestableViewModel()

        // Setup: a stalled bootstrap raised the banner, then tor got through.
        viewModel.torBlocked = true

        // Action
        viewModel.handleTorDidBecomeReady()
        let settled = await TestHelpers.waitUntil({ !viewModel.torBlocked })

        // Assert
        #expect(settled)
        #expect(!viewModel.torBlocked)
    }

    @Test @MainActor
    func handleTorWillStart_clearsBlockedBanner() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torBlocked = true

        viewModel.handleTorWillStart()
        let settled = await TestHelpers.waitUntil({ !viewModel.torBlocked })

        #expect(settled)
        #expect(!viewModel.torBlocked)
    }

    @Test @MainActor
    func handleTorWillRestart_clearsBlockedBannerAndStallFlag() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torBlocked = true
        viewModel.torStallAnnounced = true

        viewModel.handleTorWillRestart()
        let settled = await TestHelpers.waitUntil({
            !viewModel.torBlocked && !viewModel.torStallAnnounced && viewModel.torRestartPending
        })

        #expect(settled)
        #expect(!viewModel.torBlocked)
        #expect(!viewModel.torStallAnnounced)
        #expect(viewModel.torRestartPending)
    }
}
