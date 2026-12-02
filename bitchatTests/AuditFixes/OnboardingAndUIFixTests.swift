//
// OnboardingAndUIFixTests.swift
// bitchatTests
//
// Regression tests for the UI/UX, Onboarding, macOS Split-Layout,
// Destructive Confirmation, CoreImage QR Caching, Localization,
// and Walkie-Talkie Gesture Cancellation audit fixes.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreGraphics
import XCTest
@testable import bitchat

final class OnboardingAndUIFixTests: XCTestCase {

    // MARK: - H1: Onboarding Privacy Defaults & Mode Deferral

    @MainActor
    func test_onboardingEverydayDefaultsPreserveTorOnAndPushOff() {
        let draft = OnboardingSetupDraft.load(
            nickname: "alice",
            currentMode: .everyday,
            userTorEnabled: true,
            pushEnabled: false
        )

        XCTAssertEqual(draft.selectedMode, .everyday)
        XCTAssertTrue(draft.enableEverydayTor, "Onboarding must preserve default Tor ON")
        XCTAssertFalse(draft.enablePushNotifications, "Onboarding must preserve default Push OFF")

        var savedNickname: String?
        var appliedMode: PrivacyMode?
        var appliedTor: Bool?
        var appliedPush: Bool?
        var markedCompleted = false

        draft.apply(
            confirmed: true,
            setNickname: { savedNickname = $0 },
            applyPrivacyMode: { appliedMode = $0 },
            setEverydayTorEnabled: { appliedTor = $0 },
            configureEverydayPush: { appliedPush = $0 },
            markCompleted: { markedCompleted = true }
        )

        XCTAssertEqual(savedNickname, "alice")
        XCTAssertEqual(appliedMode, .everyday)
        XCTAssertEqual(appliedTor, true, "Confirming Everyday Mode must keep Tor enabled")
        XCTAssertEqual(appliedPush, false, "Confirming Everyday Mode must keep Push disabled")
        XCTAssertTrue(markedCompleted)
    }

    @MainActor
    func test_onboardingCloseButtonDoesNotMutateTorPushOrPrivacyMode() {
        var draft = OnboardingSetupDraft.load(
            nickname: "alice",
            currentMode: .everyday,
            userTorEnabled: true,
            pushEnabled: false
        )

        // Simulate the user experimenting with toggles and Stealth before hitting Close (X).
        draft.nickname = "changed"
        draft.enableEverydayTor = false
        draft.enablePushNotifications = true
        draft.selectMode(.stealth)

        var nicknameMutated = false
        var modeApplied = false
        var torMutated = false
        var pushMutated = false
        var markedCompleted = false

        draft.apply(
            confirmed: false,
            setNickname: { _ in nicknameMutated = true },
            applyPrivacyMode: { _ in modeApplied = true },
            setEverydayTorEnabled: { _ in torMutated = true },
            configureEverydayPush: { _ in pushMutated = true },
            markCompleted: { markedCompleted = true }
        )

        XCTAssertFalse(nicknameMutated, "Close (X) must not save draft nickname")
        XCTAssertFalse(modeApplied, "Close (X) must not apply Stealth Mode or wipe history")
        XCTAssertFalse(torMutated, "Close (X) must not disable Tor")
        XCTAssertFalse(pushMutated, "Close (X) must not enable Push")
        XCTAssertTrue(markedCompleted, "Close (X) marks onboarding seen")
    }

    @MainActor
    func test_onboardingTappingStealthDefersHistoryWipeUntilExplicitConfirmation() {
        var draft = OnboardingSetupDraft.load(
            nickname: "",
            currentMode: .everyday,
            userTorEnabled: true,
            pushEnabled: false
        )

        // Tapping Stealth in the UI only updates the draft selection.
        draft.selectMode(.stealth)
        XCTAssertEqual(draft.selectedMode, .stealth)
        XCTAssertFalse(
            draft.commitPlan(confirmed: false).shouldClearPersistedHistory,
            "Unconfirmed Stealth selection must never clear persisted history"
        )

        // Switching back to Everyday before confirming never clears history and keeps Tor ON / Push OFF.
        draft.selectMode(.everyday)
        let everydayPlan = draft.commitPlan(confirmed: true)
        XCTAssertEqual(everydayPlan.privacyMode, .everyday)
        XCTAssertFalse(everydayPlan.shouldClearPersistedHistory)
        XCTAssertEqual(everydayPlan.everydayTorEnabled, true)
        XCTAssertEqual(everydayPlan.everydayPushEnabled, false)

        // Explicitly confirming Stealth schedules the mode switch and history clear.
        draft.selectMode(.stealth)
        let stealthPlan = draft.commitPlan(confirmed: true)
        XCTAssertTrue(stealthPlan.shouldApplyMode)
        XCTAssertEqual(stealthPlan.privacyMode, .stealth)
        XCTAssertTrue(stealthPlan.shouldClearPersistedHistory)
        XCTAssertNil(stealthPlan.everydayTorEnabled)
        XCTAssertNil(stealthPlan.everydayPushEnabled)
    }

    @MainActor
    func test_onboardingRespectsExplicitUserOptOutOfTorAndOptInToPush() {
        var draft = OnboardingSetupDraft.load(
            nickname: "  bob  ",
            currentMode: .everyday,
            userTorEnabled: true,
            pushEnabled: false
        )
        draft.enableEverydayTor = false
        draft.enablePushNotifications = true

        var savedNickname: String?
        var appliedTor: Bool?
        var appliedPush: Bool?

        draft.apply(
            confirmed: true,
            setNickname: { savedNickname = $0 },
            applyPrivacyMode: { _ in },
            setEverydayTorEnabled: { appliedTor = $0 },
            configureEverydayPush: { appliedPush = $0 },
            markCompleted: {}
        )

        XCTAssertEqual(savedNickname, "bob")
        XCTAssertEqual(appliedTor, false)
        XCTAssertEqual(appliedPush, true)
    }

    func test_onboardingLegacyStealthUpgradeSwitchingDraftToEverydayKeepsTorOn() {
        var draft = OnboardingSetupDraft.load(
            nickname: "legacy",
            currentMode: .stealth,
            userTorEnabled: true,
            pushEnabled: false
        )
        draft.selectMode(.everyday)
        let plan = draft.commitPlan(confirmed: true)
        XCTAssertEqual(plan.everydayTorEnabled, true)
        XCTAssertEqual(plan.everydayPushEnabled, false)
    }

    // MARK: - H2: macOS & Split-Layout Regressions

    @MainActor
    func test_embeddedViewsDoNotApplyMacOSModalMinimumFrames() {
        XCTAssertNil(GeohashPickerView.macOSModalMinimumSize(isEmbedded: true))
        XCTAssertEqual(
            GeohashPickerView.macOSModalMinimumSize(isEmbedded: false),
            CGSize(width: 560, height: 640)
        )

        XCTAssertNil(WalkieTalkieSheetView.macOSModalMinimumSize(isEmbedded: true))
        XCTAssertEqual(
            WalkieTalkieSheetView.macOSModalMinimumSize(isEmbedded: false),
            CGSize(width: 380, height: 500)
        )
    }

    @MainActor
    func test_inlinePrivateChatDoesNotAttachDuplicateWalkieTalkieSheet() {
        XCTAssertFalse(ContentPrivateChatSheetView.shouldAttachWalkieTalkieSheet(isInline: true))
        XCTAssertTrue(ContentPrivateChatSheetView.shouldAttachWalkieTalkieSheet(isInline: false))
    }

    // MARK: - H3: Destructive Confirmation Policies

    @MainActor
    func test_appInfoRequiresConfirmationBeforeClearingPersistedHistory() {
        XCTAssertTrue(
            AppInfoView.requiresHistoryClearConfirmation(
                currentMode: .everyday,
                targetMode: .stealth,
                persistPrivateHistory: true
            )
        )
        XCTAssertFalse(
            AppInfoView.requiresHistoryClearConfirmation(
                currentMode: .everyday,
                targetMode: .stealth,
                persistPrivateHistory: false
            )
        )
        XCTAssertFalse(
            AppInfoView.requiresHistoryClearConfirmation(
                currentMode: .stealth,
                targetMode: .everyday,
                persistPrivateHistory: false
            )
        )
        XCTAssertTrue(
            AppInfoView.requiresHistoryClearConfirmationForToggle(
                currentlyPersisting: true,
                newValue: false
            )
        )
        XCTAssertFalse(
            AppInfoView.requiresHistoryClearConfirmationForToggle(
                currentlyPersisting: false,
                newValue: true
            )
        )
    }

    @MainActor
    func test_crewRadarCheckInConfirmsOnlyEmergencyStatuses() {
        XCTAssertTrue(CrewRadarSheetView.requiresConfirmation(for: .sos))
        XCTAssertTrue(CrewRadarSheetView.requiresConfirmation(for: .needHelp))
        XCTAssertFalse(CrewRadarSheetView.requiresConfirmation(for: .safe))
        XCTAssertFalse(CrewRadarSheetView.requiresConfirmation(for: .moving))
        XCTAssertFalse(CrewRadarSheetView.requiresConfirmation(for: .atMeetup))
    }

    // MARK: - M1: QRCodeImage Static CIContext & Cache

    func test_qrCodeImageCacheReusesCachedCGImageAcrossRenders() {
        QRCodeImageCache.clearCache()
        let first = QRCodeImageCache.image(for: "bitchat://verify/cache-test-1", size: 240)
        let second = QRCodeImageCache.image(for: "bitchat://verify/cache-test-1", size: 240)
        let different = QRCodeImageCache.image(for: "bitchat://verify/cache-test-2", size: 240)

        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotNil(different)
        if let first, let second, let different {
            XCTAssertTrue(first === second, "Repeated renders of the same QR payload must hit cache")
            XCTAssertFalse(first === different, "Distinct QR payloads must produce distinct images")
        }
    }

    // MARK: - M3: CompressedLocalizations Push Registered Formatting

    @MainActor
    func test_pushRegisteredStatusFormatsHost() {
        let host = "bitchat-push.fly.dev"
        let status = AppInfoView.pushRegisteredStatus(host: host)
        XCTAssertTrue(status.contains(host))
        XCTAssertFalse(status.contains("%@"))
    }

    // MARK: - M6: Walkie-Talkie Gesture Cancellation Guard

    func test_walkiePadGestureTrackerCancelsUnlockedHoldOnSystemInterruption() {
        var tracker = WalkiePadGestureTracker()
        tracker.beginHold()

        // System interrupts gesture (incoming call / alert / mic prompt):
        // @GestureState resets to false without DragGesture.onEnded firing.
        let action = tracker.handleGestureStateChanged(
            isPressed: false,
            isLockedRecording: false
        )
        XCTAssertEqual(action, .cancelActiveHold)
        XCTAssertFalse(tracker.pressStartedHold)

        // Subsequent idle updates do not re-cancel.
        XCTAssertEqual(
            tracker.handleGestureStateChanged(isPressed: false, isLockedRecording: false),
            .none
        )
    }

    func test_walkiePadGestureTrackerHandlesNormalReleaseAndSlideUpLock() {
        var tracker = WalkiePadGestureTracker()

        // Normal press and release should not trigger interruption cancel.
        tracker.beginHold()
        XCTAssertFalse(tracker.endNormally())
        XCTAssertEqual(
            tracker.handleGestureStateChanged(isPressed: false, isLockedRecording: false),
            .none
        )

        // Slide-up lock: releasing the locking drag must keep recording locked.
        tracker.beginHold()
        tracker.markLockedDuringHold()
        XCTAssertTrue(tracker.endNormally(), "Release after slide-up lock should keep locked recording active")
        XCTAssertEqual(
            tracker.handleGestureStateChanged(isPressed: false, isLockedRecording: true),
            .none
        )

        // Subsequent tap on the locked pad ends normally (false => caller stops locked recording).
        XCTAssertFalse(tracker.endNormally())
        XCTAssertEqual(
            tracker.handleGestureStateChanged(isPressed: false, isLockedRecording: false),
            .none
        )
    }
}
