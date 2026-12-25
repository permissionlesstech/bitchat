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
    nonisolated static let bundleID = Bundle.main.bundleIdentifier ?? "chat.bitchat"
    nonisolated static let groupID = resolvedGroupID(
        infoDictionary: Bundle.main.infoDictionary,
        bundleIdentifier: Bundle.main.bundleIdentifier
    )

    nonisolated static func resolvedGroupID(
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
    nonisolated static func sharedUserDefaults(
        groupID: String = BitchatApp.groupID,
        containerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        defaultsProvider: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) -> UserDefaults? {
        guard containerURLProvider(groupID) != nil else { return nil }
        return defaultsProvider(groupID)
    }

    @State private var runtime: AppRuntime?
    @AppStorage(AppTheme.storageKey, store: TestEnvironment.appUserDefaults) private var appThemeRawValue = AppTheme.liquidGlass.rawValue
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) var appDelegate
    #endif

    init() {
        #if DEBUG
        let initialRuntime: AppRuntime
        if TestEnvironment.isUITesting {
            initialRuntime = AppRuntime.makeForUITesting()
        } else if TestEnvironment.isRunningTests {
            // Keep physical-device and simulator unit-test hosts hermetic: do not
            // migrate host UserDefaults or start live BLE/Audio/Notification
            // services alongside XCTest / Swift Testing suites.
            _runtime = State(initialValue: nil)
            return
        } else {
            // Must run before AppRuntime/KeychainManager/ChatViewModel write any
            // first-launch defaults or initialize networking, so 1.x upgrades keep
            // their existing Tor and RAM-only posture until the user chooses a mode.
            PrivacyModeSettings.migrateLegacyInstallIfNeeded()
            AppLanguageSettings.migrateLegacyOverrideIfNeeded()
            let importedClip = AppClipHandoffImporter.importIfFreshInstall()
            initialRuntime = AppRuntime(importedAppClipSession: importedClip)
        }
        #else
        // Must run before AppRuntime/KeychainManager/ChatViewModel write any
        // first-launch defaults or initialize networking, so 1.x upgrades keep
        // their existing Tor and RAM-only posture until the user chooses a mode.
        PrivacyModeSettings.migrateLegacyInstallIfNeeded()
        AppLanguageSettings.migrateLegacyOverrideIfNeeded()
        let importedClip = AppClipHandoffImporter.importIfFreshInstall()
        let initialRuntime = AppRuntime(importedAppClipSession: importedClip)
        #endif
        #if os(iOS)
        AppDelegate.registeredRuntime = initialRuntime
        #endif
        _runtime = State(initialValue: initialRuntime)
        #if DEBUG
        if !TestEnvironment.isUITesting {
            UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        }
        #else
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let runtime {
                    AppWindowContent(runtime: runtime, appThemeRawValue: appThemeRawValue) {
                        appDelegate.runtime = runtime
                        runtime.start()
                    }
                } else {
                    Color.clear
                }
            }
            .defaultAppStorage(TestEnvironment.appUserDefaults)
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 680)
        .windowResizability(.contentMinSize)
        .commands { RootTabCommands() }
        #endif
    }
}

#if os(macOS)
private struct RootTabSelectionKey: FocusedValueKey {
    typealias Value = @MainActor (AppRootTab) -> Void
}

extension FocusedValues {
    var selectBitchatTab: (@MainActor (AppRootTab) -> Void)? {
        get { self[RootTabSelectionKey.self] }
        set { self[RootTabSelectionKey.self] = newValue }
    }
}

/// Each window publishes its own handler, including when a text field has focus.
private struct RootTabCommands: Commands {
    @FocusedValue(\.selectBitchatTab) private var selectTab

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(String(localized: "chats.accessibility.settings", defaultValue: "Settings…", comment: "macOS Settings menu command")) {
                selectTab?(.settings)
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(selectTab == nil)
        }
        CommandMenu(String(localized: "commands.menu.navigate", defaultValue: "Navigate", comment: "macOS Navigate menu title")) {
            Button(String(localized: "tabs.chats", defaultValue: "Chats", comment: "macOS Navigate menu item for Chats tab")) {
                selectTab?(.chats)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(selectTab == nil)

            Button(String(localized: "tabs.nearby", defaultValue: "Nearby", comment: "macOS Navigate menu item for Nearby tab")) {
                selectTab?(.nearby)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(selectTab == nil)

            Button(String(localized: "tabs.places", defaultValue: "Places", comment: "macOS Navigate menu item for Places tab")) {
                selectTab?(.places)
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(selectTab == nil)

            Button(String(localized: "chats.accessibility.settings", defaultValue: "Settings", comment: "macOS Navigate menu item for Settings tab")) {
                selectTab?(.settings)
            }
            .keyboardShortcut("4", modifiers: .command)
            .disabled(selectTab == nil)
        }
    }
}
#endif

#if os(iOS)
import BackgroundTasks
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Fallback reference populated in `BitchatApp.init()` so cold background
    /// launches (`BGAppRefreshTask`, silent push) reach `AppRuntime` even before
    /// SwiftUI fires `ContentView.onAppear`.
    @MainActor static weak var registeredRuntime: AppRuntime?
    weak var runtime: AppRuntime?

    @MainActor
    private var resolvedRuntime: AppRuntime? {
        runtime ?? Self.registeredRuntime
    }

    /// Fails closed when the runtime is not attached yet or while persisted
    /// disappearing timers are still loading, and checks open or in-memory
    /// RAM-only conversations across short/stable peer-ID aliases.
    @MainActor
    static func hasActiveRAMOnlySurface(in runtime: AppRuntime?) -> Bool {
        guard let runtime else { return true }
        return runtime.chatViewModel.hasActiveRAMOnlyConversation()
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG
        if TestEnvironment.isUITesting || TestEnvironment.isRunningTests {
            return true
        }
        #endif
        // Clear any unencrypted snapshots cached under builds where Everyday
        // Mode defaulted the cover off, wire up per-conversation RAM-only
        // detection, and install before the first background transition.
        PrivacyScreen.shared.clearPreMigrationSnapshotsIfNeeded()
        PrivacyScreen.shared.setSensitiveSurfaceProvider { [weak self] in
            Self.hasActiveRAMOnlySurface(in: self?.resolvedRuntime)
        }
        PrivacyScreen.shared.install()
        Self.registerBackgroundRefreshTask(appDelegate: self)
        Task { @MainActor in
            PushWakeupService.shared.syncExtensionBridgeIfAvailable()
        }
        let restoredCentrals = (launchOptions?[.bluetoothCentrals] as? [String]) ?? []
        let restoredPeripherals = (launchOptions?[.bluetoothPeripherals] as? [String]) ?? []
        if !restoredCentrals.isEmpty || !restoredPeripherals.isEmpty {
            resolvedRuntime?.handleBluetoothBackgroundRestorationLaunch(
                centralIdentifiers: restoredCentrals,
                peripheralIdentifiers: restoredPeripherals
            )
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
            guard let runtime = self?.resolvedRuntime else {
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
        resolvedRuntime?.applicationWillTerminate()
    }

    /// Registers `BGTaskScheduler` from a `nonisolated` context so Swift 6 does
    /// not infer `@MainActor` isolation on the non-`@Sendable` Objective-C
    /// `(BGTask) -> Void` launch block. When `using: nil` is passed,
    /// `BackgroundTasks` invokes the block on a private background serial queue,
    /// where an inherited `@MainActor` check crashes with `_dispatch_assert_queue_fail`.
    private nonisolated static func registerBackgroundRefreshTask(appDelegate: AppDelegate) {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: PushWakeupSettings.bgRefreshTaskIdentifier,
            using: nil
        ) { [weak appDelegate] task in
            dispatchBackgroundRefreshLaunch(
                task,
                appDelegate: appDelegate,
                asRefreshTask: { $0 as? BGAppRefreshTask },
                complete: { task, success in
                    task.setTaskCompleted(success: success)
                }
            )
        }
    }

    nonisolated static func dispatchBackgroundRefreshLaunch<TaskObject: AnyObject>(
        _ task: TaskObject,
        appDelegate: AppDelegate?,
        asRefreshTask: (TaskObject) -> BGAppRefreshTask?,
        complete: (TaskObject, Bool) -> Void
    ) {
        guard let refreshTask = asRefreshTask(task) else {
            complete(task, false)
            return
        }
        nonisolated(unsafe) let boxedTask = refreshTask
        Task { @MainActor [weak appDelegate] in
            guard let runtime = appDelegate?.resolvedRuntime else {
                boxedTask.setTaskCompleted(success: false)
                return
            }
            await runtime.handleBackgroundRefreshTask(boxedTask)
        }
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

struct NotificationPayload: Equatable, Sendable {
    var peerID: String?
    var isWakeup = false
    var handoffID: String?
    var hasHandoffID = false
    var target: String?
    var deepLink: String?
    var isSilentControl = false
    var eventID: String?

    nonisolated init(
        peerID: String? = nil,
        isWakeup: Bool = false,
        handoffID: String? = nil,
        hasHandoffID: Bool? = nil,
        target: String? = nil,
        deepLink: String? = nil,
        isSilentControl: Bool = false,
        eventID: String? = nil
    ) {
        self.peerID = peerID
        self.isWakeup = isWakeup
        self.handoffID = handoffID
        self.hasHandoffID = hasHandoffID ?? (handoffID != nil)
        self.target = target
        self.deepLink = deepLink
        self.isSilentControl = isSilentControl
        self.eventID = eventID
    }

    nonisolated init(userInfo: [AnyHashable: Any]) {
        self.peerID = userInfo["peerID"] as? String
        self.isWakeup = (userInfo["bitchat_wakeup"] as? Bool) == true
        self.handoffID = userInfo["bitchat_handoff_id"] as? String
        self.hasHandoffID = userInfo["bitchat_handoff_id"] != nil
        self.target = userInfo["target"] as? String
        self.deepLink = userInfo["deeplink"] as? String
        self.isSilentControl = (userInfo["bitchat_silent_control"] as? Bool) == true
        self.eventID = userInfo["event_id"] as? String
    }
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationDelegate()
    @MainActor weak var runtime: AppRuntime?
    let waveFlushDelay: Duration

    init(waveFlushDelay: Duration = .milliseconds(350)) {
        self.waveFlushDelay = waveFlushDelay
        super.init()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        handleReceivedNotification(
            identifier: response.notification.request.identifier,
            actionIdentifier: response.actionIdentifier,
            payload: NotificationPayload(userInfo: response.notification.request.content.userInfo),
            isRemote: response.notification.request.trigger is UNPushNotificationTrigger,
            completionHandler: completionHandler
        )
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        handleWillPresentNotification(
            identifier: notification.request.identifier,
            payload: NotificationPayload(userInfo: notification.request.content.userInfo),
            completionHandler: completionHandler
        )
    }

    func handleReceivedNotification(
        identifier: String,
        actionIdentifier: String,
        payload: NotificationPayload,
        isRemote: Bool = false,
        completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let finish = completionHandler
        let waveFlushDelay = self.waveFlushDelay

        // Complete on the main actor after the response is handled: UIKit's
        // completion handler asserts main-thread execution (the nonisolated
        // Swift `async` delegate bridge invokes it on the cooperative pool and
        // aborts), and for a background wave action the system may suspend the
        // app as soon as the handler runs, which would drop the queued BLE send.
        Task { @MainActor in
            await self.runtime?.handleNotificationResponse(
                identifier: identifier,
                actionIdentifier: actionIdentifier,
                payload: payload,
                isRemote: isRemote
            )
            if actionIdentifier == NotificationService.waveActionID,
               waveFlushDelay > .zero {
                // Give CoreBluetooth a brief window to flush the queued GATT
                // write before returning control to the system.
                try? await Task.sleep(for: waveFlushDelay)
            }
            finish()
        }
    }

    func handleWillPresentNotification(
        identifier: String,
        payload: NotificationPayload,
        completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        nonisolated(unsafe) let finish = completionHandler

        Task { @MainActor in
            let options = await self.runtime?.presentationOptions(
                forNotificationIdentifier: identifier,
                payload: payload
            ) ?? [.banner, .sound]
            finish(options)
        }
    }
}

extension EnvironmentValues {
    @Entry var friendInviteSceneID: UUID?
}

private struct AppWindowContent: View {
    let runtime: AppRuntime
    let appThemeRawValue: String
    let onAppear: () -> Void
    @State private var sceneID = UUID()
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    var body: some View {
        ContentView()
            .environment(\.friendInviteSceneID, sceneID)
            .environment(\.appTheme, AppTheme(rawValue: appThemeRawValue) ?? .liquidGlass)
            .installAppEnvironment(runtime.environmentModels)
            .onAppear {
                onAppear()
            }
            .onOpenURL { url in
                runtime.handleOpenURL(url, inviteSceneID: sceneID)
            }
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                if let url = activity.webpageURL {
                    runtime.handleOpenURL(url, inviteSceneID: sceneID)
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
}
