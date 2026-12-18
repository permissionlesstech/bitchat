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

    // MARK: - Debounced Transient Banner Tests

    @Test @MainActor
    func handleTorWillStart_debouncesBeforeSurfacingAndAddsNoChatMessages() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.05

        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        viewModel.switchLocationChannel(to: channel)
        let initialCount = viewModel.messages.count

        viewModel.handleTorWillStart()

        // Recorded immediately as pending, but hidden until debounce elapses.
        #expect(viewModel.torPendingActivity == .starting)
        #expect(viewModel.torTransientStatus == nil)

        let surfaced = await TestHelpers.waitUntil({ viewModel.torTransientStatus == .starting })
        #expect(surfaced)
        #expect(viewModel.messages.count == initialCount)
    }

    @Test @MainActor
    func handleTorWillRestart_debouncesBeforeSurfacingAndAddsNoChatMessages() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.05

        // Trigger while on mesh, then switch to a location channel: no stale
        // Tor system messages should ever be queued or flushed into chat.
        viewModel.handleTorWillRestart()
        #expect(viewModel.torPendingActivity == .restarting)
        #expect(viewModel.torTransientStatus == nil)

        let surfaced = await TestHelpers.waitUntil({ viewModel.torTransientStatus == .restarting })
        #expect(surfaced)

        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        viewModel.switchLocationChannel(to: channel)
        #expect(viewModel.messages.isEmpty)

        // Becoming ready clears the banner silently with no "tor restarted" chat line.
        viewModel.handleTorDidBecomeReady()
        #expect(viewModel.torTransientStatus == nil)
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.messages.isEmpty)
    }

    @Test @MainActor
    func fastRecoveryBeforeDebounce_neverFlashesBanner() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.1

        viewModel.handleTorWillRestart()
        #expect(viewModel.torPendingActivity == .restarting)
        #expect(viewModel.torTransientStatus == nil)

        // Tor comes back before the debounce window expires.
        viewModel.handleTorDidBecomeReady()
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.torTransientStatus == nil)

        // Even after the original debounce window passes, the banner stays nil.
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(viewModel.torTransientStatus == nil)
    }

    @Test @MainActor
    func handleTorWillStart_midRestart_preservesRestartingStatus() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.05

        // Arti posts `.TorWillRestart`, stops, then calls `startIfNeeded()`
        // which posts `.TorWillStart`. Keep `.restarting` throughout.
        viewModel.handleTorWillRestart()
        viewModel.handleTorWillStart()

        #expect(viewModel.torPendingActivity == .restarting)
        let surfaced = await TestHelpers.waitUntil({ viewModel.torTransientStatus == .restarting })
        #expect(surfaced)

        // Another `.TorWillStart` while already visible still keeps `.restarting`.
        viewModel.handleTorWillStart()
        #expect(viewModel.torTransientStatus == .restarting)
    }

    @Test @MainActor
    func handleTorWillRestart_upgradesPendingAndVisibleStartingState() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.05

        viewModel.handleTorWillStart()
        #expect(viewModel.torPendingActivity == .starting)

        // Interface switch during initial bootstrap upgrades pending state to `.restarting`.
        viewModel.handleTorWillRestart()
        #expect(viewModel.torPendingActivity == .restarting)

        let surfaced = await TestHelpers.waitUntil({ viewModel.torTransientStatus == .restarting })
        #expect(surfaced)
    }

    @Test @MainActor
    func handleTorWillStart_andRestart_whenTorPreferenceOff_stayQuiet() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0
        viewModel.userDefaults.set(false, forKey: NetworkActivationService.torPreferenceKey)

        viewModel.handleTorWillStart()
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.torTransientStatus == nil)

        viewModel.handleTorWillRestart()
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.torTransientStatus == nil)
    }

    // MARK: - Stall, Dormancy, and Preference Transitions

    @Test @MainActor
    func handleTorBootstrapDidStall_promotesTransientBannerToBlockedWithoutChatMessages() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0

        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pruydq"))
        viewModel.switchLocationChannel(to: channel)

        viewModel.handleTorWillRestart()
        #expect(viewModel.torTransientStatus == .restarting)

        viewModel.handleTorBootstrapDidStall()
        #expect(viewModel.torTransientStatus == nil)
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.torBlocked)
        #expect(viewModel.messages.isEmpty)
    }

    @Test @MainActor
    func handleTorDidBecomeReady_clearsBlockedAndTransientBanners() {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0
        viewModel.torBlocked = true
        viewModel.handleTorWillRestart()
        viewModel.torBlocked = true

        viewModel.handleTorDidBecomeReady()

        #expect(!viewModel.torBlocked)
        #expect(viewModel.torTransientStatus == nil)
        #expect(viewModel.torPendingActivity == nil)
    }

    @Test @MainActor
    func handleTorWillStart_clearsBlockedBanner() {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0
        viewModel.torBlocked = true

        viewModel.handleTorWillStart()

        #expect(!viewModel.torBlocked)
        #expect(viewModel.torTransientStatus == .starting)
    }

    @Test @MainActor
    func handleTorWillRestart_clearsBlockedBanner() {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0
        viewModel.torBlocked = true

        viewModel.handleTorWillRestart()

        #expect(!viewModel.torBlocked)
        #expect(viewModel.torTransientStatus == .restarting)
    }

    @Test @MainActor
    func handleTorPreferenceChanged_resetsAllBannerState() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.05
        viewModel.torBlocked = true
        viewModel.handleTorWillRestart()
        viewModel.torBlocked = true

        viewModel.handleTorPreferenceChanged()

        #expect(!viewModel.torBlocked)
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.torTransientStatus == nil)

        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(viewModel.torTransientStatus == nil)
    }

    @Test @MainActor
    func handleTorDidStop_cancelsPendingAndClearsVisibleTransientAndBlockedBanners() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0.05

        viewModel.handleTorWillRestart()
        let surfaced = await TestHelpers.waitUntil({ viewModel.torTransientStatus == .restarting })
        #expect(surfaced)
        viewModel.torBlocked = true

        viewModel.handleTorDidStop()
        #expect(!viewModel.torBlocked)
        #expect(viewModel.torPendingActivity == nil)
        #expect(viewModel.torTransientStatus == nil)

        // Also cancels an in-flight debounce timer before it can fire.
        viewModel.handleTorWillRestart()
        viewModel.torBlocked = true
        viewModel.handleTorDidStop()
        #expect(!viewModel.torBlocked)
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(viewModel.torTransientStatus == nil)
    }

    @Test @MainActor
    func appChromeModel_mirrorsTorTransientStatus() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.torTransientBannerDebounce = 0
        let chromeModel = AppChromeModel(
            chatViewModel: viewModel,
            privateInboxModel: PrivateInboxModel(conversations: ConversationStore())
        )

        #expect(chromeModel.torTransientStatus == nil)

        viewModel.handleTorWillRestart()
        let mirroredRestart = await TestHelpers.waitUntil({ chromeModel.torTransientStatus == .restarting })
        #expect(mirroredRestart)

        viewModel.handleTorDidBecomeReady()
        let mirroredReady = await TestHelpers.waitUntil({ chromeModel.torTransientStatus == nil })
        #expect(mirroredReady)
    }
}
