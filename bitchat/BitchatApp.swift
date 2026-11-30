//
// BitchatApp.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
import UserNotifications

@main
struct BitchatApp: App {
    static let bundleID = Bundle.main.bundleIdentifier ?? "chat.bitchat"
    static let groupID = resolvedGroupID(
        infoDictionary: Bundle.main.infoDictionary,
        bundleIdentifier: Bundle.main.bundleIdentifier
    )

    static func resolvedGroupID(
        infoDictionary: [String: Any]?,
        bundleIdentifier: String?
    ) -> String {
        if let configured = (infoDictionary?["AppGroupID"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        let resolvedBundleID = bundleIdentifier ?? "chat.bitchat"
        return "group.\(resolvedBundleID)"
    }

    /// Returns shared `UserDefaults` for the configured App Group only when the
    /// running binary is entitled to that container. Calling
    /// `UserDefaults(suiteName:)` for an unprovisioned App Group detaches from
    /// `cfprefsd` and logs `Container: (null)` on every launch.
    static func sharedUserDefaults(
        groupID: String = BitchatApp.groupID,
        containerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        defaultsProvider: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) -> UserDefaults? {
        guard containerURLProvider(groupID) != nil else { return nil }
        return defaultsProvider(groupID)
    }

    @State private var runtime: AppRuntime
    @AppStorage(AppTheme.storageKey) private var appThemeRawValue = AppTheme.liquidGlass.rawValue
    #if os(iOS)
    @Environment(\.scenePhase) var scenePhase
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) var appDelegate
    #endif

    init() {
        // Must run before AppRuntime/KeychainManager/ChatViewModel write any
        // first-launch defaults or initialize networking, so 1.x upgrades keep
        // their existing Tor and RAM-only posture until the user chooses a mode.
        PrivacyModeSettings.migrateLegacyInstallIfNeeded()
        _runtime = State(initialValue: AppRuntime())
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.appTheme, AppTheme(rawValue: appThemeRawValue) ?? .liquidGlass)
                .installAppEnvironment(runtime.environmentModels)
                .onAppear {
                    appDelegate.runtime = runtime
                    runtime.start()
                }
                .onOpenURL { url in
                    runtime.handleOpenURL(url)
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL {
                        runtime.handleOpenURL(url)
                    }
                }
                #if os(iOS)
                .onChange(of: scenePhase) { _, newPhase in
                    runtime.handleScenePhaseChange(newPhase)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    runtime.handleDidBecomeActiveNotification()
                }
                #elseif os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    runtime.handleMacDidBecomeActiveNotification()
                }
                #endif
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        #endif
    }
}

#if os(iOS)
import BackgroundTasks
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    weak var runtime: AppRuntime?
    private lazy var privacyScreen = PrivacyScreen(isRAMOnlyChatOpen: { [weak self] in
        guard let runtime = self?.runtime else { return true }
        guard let peerID = runtime.conversations.selectedPrivatePeerID else { return false }
        return runtime.chatViewModel.disappearingTimer(for: peerID) == .ephemeral
    })

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if !TestEnvironment.isRunningTests {
            // Both the previous default and an explicit opt-out could have saved chat previews.
            privacyScreen.clearPreMigrationSnapshotsIfNeeded()
        }
        privacyScreen.install()
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: PushWakeupSettings.bgRefreshTaskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor [weak self] in
                await self?.runtime?.handleBackgroundRefreshTask(refreshTask)
            }
        }
        Task { @MainActor in
            PushWakeupService.shared.syncExtensionBridgeIfAvailable()
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in
            PushWakeupService.shared.updateDeviceToken(deviceToken)
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in
            PushWakeupService.shared.handleRegistrationFailure(error)
        }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let runtime = self?.runtime else {
                completionHandler(.noData)
                return
            }
            let outcome = await runtime.handleSilentPushWakeup(userInfo: userInfo)
            switch outcome {
            case .newData: completionHandler(.newData)
            case .noData: completionHandler(.noData)
            case .failed: completionHandler(.failed)
            }
        }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        runtime?.applicationWillTerminate()
    }
}
#endif

#if os(macOS)
import AppKit

final class MacAppDelegate: NSObject, NSApplicationDelegate {
    weak var runtime: AppRuntime?

    func applicationWillTerminate(_ notification: Notification) {
        runtime?.applicationWillTerminate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
#endif

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationDelegate()
    @MainActor weak var runtime: AppRuntime?

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let identifier = response.notification.request.identifier
        let actionIdentifier = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo

        // Complete only after the response is handled: for a background
        // action (👋 wave) the system may suspend the app the moment the
        // completion handler runs, which would drop the queued BLE send.
        Task { @MainActor in
            self.runtime?.handleNotificationResponse(
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                userInfo: userInfo
            )
            if actionIdentifier == NotificationService.waveActionID {
                // Give CoreBluetooth a brief window to flush the queued GATT
                // write before returning control to the system.
                try? await Task.sleep(for: .milliseconds(350))
            }
            completionHandler()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let identifier = notification.request.identifier
        let userInfo = notification.request.content.userInfo

        Task { @MainActor in
            let options = await self.runtime?.presentationOptions(
                forNotificationIdentifier: identifier,
                userInfo: userInfo
            ) ?? [.banner, .sound]
            completionHandler(options)
        }
    }
}
