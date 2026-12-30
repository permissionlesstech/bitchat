//
// BitchatCriticalFlowsUITests.swift
// bitchatUITests
//
// End-to-end iOS Simulator UI tests exercising critical user flows:
// onboarding, composing and sending a public mesh message, Settings
// privacy mode and panic-wipe confirmation alert, and root tab switching.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import XCTest

final class BitchatCriticalFlowsUITests: XCTestCase {
    private enum AccessibilityID {
        static let onboardingScroll = "bitchat.onboarding.scroll"
        static let onboardingNickname = "bitchat.onboarding.nickname"
        static let onboardingGetStarted = "bitchat.onboarding.get_started"
        static let composerInput = "bitchat.composer.input"
        static let composerSend = "bitchat.composer.send"
        static let messagesList = "bitchat.messages.list"
        static let navMenu = "bitchat.nav.menu"
        static let navChats = "bitchat.nav.tab.chats"
        static let navNearby = "bitchat.nav.tab.nearby"
        static let navPlaces = "bitchat.nav.tab.places"
        static let navSettings = "bitchat.nav.tab.settings"
        static let settingsPrivacyMode = "bitchat.settings.privacy_mode"
        static let settingsPanicWipe = "bitchat.settings.panic_wipe"
        static let settingsLiveVoice = "bitchat.settings.voice.live"
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Tests

    @MainActor
    func testOnboardingFlowCompletesIntoMainChat() {
        let app = launchApp(arguments: ["--ui-testing", "--ui-testing-show-onboarding"])

        let nicknameField = app.textFields[AccessibilityID.onboardingNickname]
        XCTAssertTrue(
            nicknameField.waitForExistence(timeout: 10),
            "Onboarding nickname field should appear when launched with --ui-testing-show-onboarding"
        )

        nicknameField.tap()
        nicknameField.typeText("MeshTester\n")

        let onboardingScroll = app.scrollViews[AccessibilityID.onboardingScroll]
        let getStartedButton = app.buttons[AccessibilityID.onboardingGetStarted]
        XCTAssertTrue(
            scrollUntilHittable(getStartedButton, in: onboardingScroll.exists ? onboardingScroll : app.scrollViews.firstMatch, app: app),
            "Onboarding Get Started button should be reachable"
        )
        getStartedButton.tap()

        XCTAssertTrue(
            waitForDisappearance(of: getStartedButton, timeout: 10),
            "Onboarding sheet should dismiss after tapping Get Started"
        )

        selectRootTab(identifier: AccessibilityID.navNearby, title: "Nearby", in: app)

        let composerInput = app.textFields[AccessibilityID.composerInput]
        XCTAssertTrue(
            composerInput.waitForExistence(timeout: 10),
            "Main public chat composer should appear after onboarding completes"
        )
    }

    @MainActor
    func testComposerTypesAndSendsPublicMeshMessage() {
        let app = launchApp(arguments: ["--ui-testing", "--ui-testing-skip-onboarding"])

        selectRootTab(identifier: AccessibilityID.navNearby, title: "Nearby", in: app)

        let messagesList = app.scrollViews[AccessibilityID.messagesList]
        XCTAssertTrue(
            messagesList.waitForExistence(timeout: 10),
            "Public mesh message list should exist on the Nearby tab"
        )

        let composerInput = app.textFields[AccessibilityID.composerInput]
        XCTAssertTrue(
            composerInput.waitForExistence(timeout: 10),
            "Composer text field should exist on the Nearby tab"
        )

        let sampleMessage = "Hello mesh UI test"
        composerInput.tap()
        composerInput.typeText(sampleMessage)

        let sendButton = app.buttons[AccessibilityID.composerSend]
        XCTAssertTrue(
            sendButton.waitForExistence(timeout: 5),
            "Send button should appear after entering message text"
        )
        XCTAssertTrue(sendButton.isEnabled, "Send button should be enabled for non-empty text")
        sendButton.tap()

        let sentMessagePredicate = NSPredicate(format: "label CONTAINS %@", sampleMessage)
        let sentMessageElement = app.staticTexts.containing(sentMessagePredicate).firstMatch
        XCTAssertTrue(
            sentMessageElement.waitForExistence(timeout: 10),
            "Sent public mesh message '\(sampleMessage)' should appear in the timeline"
        )
    }

    @MainActor
    func testSettingsPrivacyModeSwitchAndPanicWipeConfirmationAlert() {
        let app = launchApp(arguments: ["--ui-testing", "--ui-testing-skip-onboarding"])

        selectRootTab(identifier: AccessibilityID.navSettings, title: "Settings", in: app)

        let privacyModeControl = app.segmentedControls[AccessibilityID.settingsPrivacyMode]
        XCTAssertTrue(
            privacyModeControl.waitForExistence(timeout: 10),
            "Privacy Mode segmented control should be visible in Settings"
        )

        let stealthSegment = privacyModeControl.buttons["Stealth"]
        let everydaySegment = privacyModeControl.buttons["Everyday"]
        XCTAssertTrue(everydaySegment.exists, "Everyday privacy mode option should exist")
        XCTAssertTrue(stealthSegment.exists, "Stealth privacy mode option should exist")
        XCTAssertTrue(
            waitForSelection(of: everydaySegment, isSelected: true, timeout: 5),
            "Settings should launch in Everyday privacy mode"
        )
        XCTAssertFalse(stealthSegment.isSelected, "Stealth should not be selected initially")

        // Switching from Everyday (with local history enabled) to Stealth requires confirmation.
        stealthSegment.tap()
        let switchAlert = app.alerts["Switch to Stealth Mode?"]
        XCTAssertTrue(
            switchAlert.waitForExistence(timeout: 5),
            "Switching from Everyday with saved history to Stealth must present the confirmation alert"
        )
        let confirmSwitch = switchAlert.buttons["Switch & Delete History"]
        XCTAssertTrue(
            confirmSwitch.exists,
            "Stealth switch confirmation alert must include 'Switch & Delete History'"
        )
        confirmSwitch.tap()
        XCTAssertTrue(
            waitForDisappearance(of: switchAlert, timeout: 5),
            "Confirming Stealth switch should dismiss the alert"
        )
        XCTAssertTrue(
            waitForSelection(of: stealthSegment, isSelected: true, timeout: 5),
            "Stealth mode must become selected after confirming the switch"
        )
        XCTAssertFalse(
            everydaySegment.isSelected,
            "Everyday mode must be deselected while Stealth mode is active"
        )

        // Switch back to Everyday and verify the mode transition completes cleanly.
        everydaySegment.tap()
        XCTAssertTrue(
            waitForSelection(of: everydaySegment, isSelected: true, timeout: 5),
            "Everyday mode must become selected after switching back from Stealth"
        )
        XCTAssertFalse(
            stealthSegment.isSelected,
            "Stealth mode must be deselected after switching back to Everyday"
        )

        let panicWipeButton = app.buttons[AccessibilityID.settingsPanicWipe]
        XCTAssertTrue(
            scrollUntilHittable(panicWipeButton, in: app.scrollViews.firstMatch, app: app),
            "Panic Wipe button should be reachable by scrolling Settings"
        )
        panicWipeButton.tap()

        let panicAlert = app.alerts.firstMatch
        XCTAssertTrue(
            panicAlert.waitForExistence(timeout: 5),
            "Tapping Panic Wipe should present the destructive confirmation alert"
        )

        let cancelButton = panicAlert.buttons["Cancel"]
        XCTAssertTrue(cancelButton.exists, "Panic Wipe confirmation alert must include a Cancel button")
        XCTAssertTrue(
            panicAlert.buttons["Wipe Everything"].exists,
            "Panic Wipe confirmation alert must include the destructive confirmation button"
        )

        cancelButton.tap()

        XCTAssertTrue(
            waitForDisappearance(of: panicAlert, timeout: 5),
            "Cancelling the Panic Wipe confirmation alert should dismiss it safely"
        )
        XCTAssertTrue(
            panicWipeButton.exists,
            "Settings should remain interactive after cancelling Panic Wipe"
        )
    }

    @MainActor
    func testMainNavigationTabsSwitchCleanly() {
        let app = launchApp(arguments: ["--ui-testing", "--ui-testing-skip-onboarding"])

        // Initial landing tab is Chats (rendered as either the wide 1-tap strip
        // on iPad/split layouts or the compact dropdown menu on iPhone).
        XCTAssertTrue(
            waitForNavigationSelection(identifier: AccessibilityID.navChats, title: "Chats", in: app),
            "Root navigation should launch on the Chats tab"
        )

        // Chats -> Nearby
        selectRootTab(identifier: AccessibilityID.navNearby, title: "Nearby", in: app)
        XCTAssertTrue(
            app.textFields[AccessibilityID.composerInput].waitForExistence(timeout: 10),
            "Nearby tab should display the mesh composer"
        )

        // Nearby -> Places
        selectRootTab(identifier: AccessibilityID.navPlaces, title: "Places", in: app)
        XCTAssertTrue(
            waitForNavigationSelection(identifier: AccessibilityID.navPlaces, title: "Places", in: app),
            "Places tab should become active"
        )

        // Places -> Settings
        selectRootTab(identifier: AccessibilityID.navSettings, title: "Settings", in: app)
        XCTAssertTrue(
            app.segmentedControls[AccessibilityID.settingsPrivacyMode].waitForExistence(timeout: 10),
            "Settings tab should display Privacy Mode controls"
        )

        // Settings -> Chats
        selectRootTab(identifier: AccessibilityID.navChats, title: "Chats", in: app)
        XCTAssertTrue(
            waitForNavigationSelection(identifier: AccessibilityID.navChats, title: "Chats", in: app),
            "Chats tab should become active again"
        )
    }

    /// Each launch must start clean, so a UI test cannot change the settings of
    /// the app installed on the same simulator.
    @MainActor
    func testSettingsDoNotCarryOverToTheNextLaunch() {
        let arguments = ["--ui-testing", "--ui-testing-skip-onboarding"]
        let app = launchApp(arguments: arguments)

        let liveVoice = revealLiveVoiceSwitch(in: app)
        XCTAssertEqual(liveVoice.value as? String, "0", "Live Voice should be off on a clean launch")
        liveVoice.tap()
        XCTAssertTrue(
            waitForValue("1", of: liveVoice, timeout: 5),
            "Live Voice should turn on after tapping its switch"
        )

        app.terminate()
        let relaunchedApp = launchApp(arguments: arguments)

        XCTAssertEqual(
            revealLiveVoiceSwitch(in: relaunchedApp).value as? String,
            "0",
            "A new --ui-testing launch must not see settings saved by the previous one"
        )
    }

    // MARK: - Helpers

    @MainActor
    private func revealLiveVoiceSwitch(in app: XCUIApplication) -> XCUIElement {
        selectRootTab(identifier: AccessibilityID.navSettings, title: "Settings", in: app)
        let liveVoice = app.switches[AccessibilityID.settingsLiveVoice]
        XCTAssertTrue(
            scrollUntilHittable(liveVoice, in: app.scrollViews.firstMatch, app: app),
            "Live Voice switch should be reachable by scrolling Settings"
        )
        return liveVoice
    }

    @MainActor
    private func waitForValue(_ value: String, of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func launchApp(arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        return app
    }

    private enum RootNavigationControl {
        case direct(XCUIElement)
        case menu(XCUIElement)
    }

    @MainActor
    private func waitForRootNavigationControl(
        directIdentifier: String,
        in app: XCUIApplication,
        timeout: TimeInterval = 10
    ) -> RootNavigationControl? {
        let directButton = app.buttons[directIdentifier]
        let navMenu = app.buttons[AccessibilityID.navMenu]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if directButton.exists && directButton.isHittable {
                return .direct(directButton)
            }
            if navMenu.exists && navMenu.isHittable {
                return .menu(navMenu)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        if directButton.exists {
            return .direct(directButton)
        }
        if navMenu.exists {
            return .menu(navMenu)
        }
        return nil
    }

    @MainActor
    private func selectRootTab(identifier: String, title: String, in app: XCUIApplication) {
        guard let control = waitForRootNavigationControl(directIdentifier: identifier, in: app) else {
            XCTFail("Root navigation control should exist before switching to \(title)")
            return
        }
        switch control {
        case .direct(let directButton):
            directButton.tap()
        case .menu(let navMenu):
            navMenu.tap()

            let identifiedMenuItem = app.buttons[identifier]
            if identifiedMenuItem.waitForExistence(timeout: 3) {
                identifiedMenuItem.tap()
                return
            }

            let titledMenuItem = app.buttons[title]
            XCTAssertTrue(
                titledMenuItem.waitForExistence(timeout: 5),
                "Navigation menu should contain \(title) option"
            )
            titledMenuItem.tap()
        }
    }

    @MainActor
    private func waitForNavigationSelection(
        identifier: String,
        title: String,
        in app: XCUIApplication,
        timeout: TimeInterval = 10
    ) -> Bool {
        let directButton = app.buttons[identifier]
        let navMenu = app.buttons[AccessibilityID.navMenu]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if directButton.exists && directButton.isSelected {
                return true
            }
            if navMenu.exists && navMenu.label == title {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return (directButton.exists && directButton.isSelected)
            || (navMenu.exists && navMenu.label == title)
    }

    @MainActor
    private func scrollUntilHittable(
        _ element: XCUIElement,
        in scrollView: XCUIElement,
        app: XCUIApplication,
        maxSwipes: Int = 8
    ) -> Bool {
        if element.waitForExistence(timeout: 2) && element.isHittable {
            return true
        }
        let container = scrollView.exists ? scrollView : app
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return true
            }
            container.swipeUp()
        }
        return element.exists && element.isHittable
    }

    @MainActor
    private func waitForSelection(
        of element: XCUIElement,
        isSelected: Bool,
        timeout: TimeInterval
    ) -> Bool {
        let predicate = NSPredicate(format: "isSelected == %@", NSNumber(value: isSelected))
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
