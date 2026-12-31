//
// TestEnvironment.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Process-level test-environment detection for singletons that must swap a
/// real OS-backed dependency (keychain, persistent defaults, notifications)
/// for an in-memory one under test.
enum TestEnvironment {
    #if DEBUG
    /// True when the app is launched by XCUITest with the `--ui-testing` flag.
    static let isUITesting: Bool = {
        ProcessInfo.processInfo.arguments.contains("--ui-testing")
    }()

    /// Forces onboarding to be skipped during `--ui-testing` launches.
    static let uiTestingSkipOnboarding: Bool = {
        isUITesting && ProcessInfo.processInfo.arguments.contains("--ui-testing-skip-onboarding")
    }()

    /// Forces onboarding to be presented cleanly on `--ui-testing` launches.
    static let uiTestingShowOnboarding: Bool = {
        isUITesting && ProcessInfo.processInfo.arguments.contains("--ui-testing-show-onboarding")
    }()

    /// Ephemeral per-launch `UserDefaults` suite so `--ui-testing` launches
    /// start from clean state and never touch the host app's `.standard` domain.
    /// `UserDefaults` is documented thread-safe by Foundation.
    nonisolated(unsafe) private static let uiTestingUserDefaults: UserDefaults = {
        let suiteName = scratchSuiteName("chat.bitchat.uitests")
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }()
    #endif

    /// True when running under XCTest / Swift Testing, UI tests, or in CI.
    /// Compiled out of Release builds so shell environment variables or launch
    /// arguments cannot disable persistence, notifications, location, or
    /// panic-wipe cleanup in shipping binaries.
    static let isRunningTests: Bool = {
        #if DEBUG
        if isUITesting { return true }
        let env = ProcessInfo.processInfo.environment
        return NSClassFromString("XCTestCase") != nil ||
               env["XCTestConfigurationFilePath"] != nil ||
               env["XCTestBundlePath"] != nil ||
               env["GITHUB_ACTIONS"] != nil ||
               env["CI"] != nil
        #else
        return false
        #endif
    }()

    /// Defaults store for app-level UI state. Production always uses `.standard`;
    /// Debug `--ui-testing` launches use a fresh per-launch suite.
    static var appUserDefaults: UserDefaults {
        #if DEBUG
        if isUITesting { return uiTestingUserDefaults }
        #endif
        return .standard
    }

    /// A new `UserDefaults` suite name for a test.
    ///
    /// The name is an absolute path in the temporary folder. With a plain name,
    /// each test run leaves a file in `~/Library/Preferences`, and
    /// `removePersistentDomain` does not delete that file.
    static func scratchSuiteName(_ prefix: String) -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-test-defaults", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(prefix).\(UUID().uuidString)").path
    }
}
