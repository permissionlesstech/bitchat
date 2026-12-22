//
// PrivacyScreen.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
#if os(iOS)
import BitLogger
@preconcurrency import UIKit

/// Covers the window while the app is backgrounded when app-switcher privacy
/// is active (on by default, opt-out for standard persisted chats in Everyday
/// Mode when local history is persisted, and always on in Stealth Mode,
/// RAM-only history mode, while a per-conversation RAM-only chat is active, or
/// while a sensitive sheet is presented), so the snapshot iOS writes to disk
/// for the app switcher shows a placeholder instead of an open conversation.
///
/// The cover is added synchronously on `didEnterBackground` (scene and app
/// notifications) rather than `willResignActive`, and removed synchronously on
/// `willEnterForeground` (with `didBecomeActive` as fallback):
/// - UIKit captures the persisted app-switcher snapshot *after*
///   `didEnterBackground` returns; calling `layoutIfNeeded()` synchronously
///   guarantees the placeholder is laid out in the render tree before capture.
/// - Avoiding `willResignActive` prevents Control Center, Notification Center,
///   Face ID, and system alerts from flashing the placeholder over the chat.
/// - Removing on `willEnterForeground` clears the cover before the foreground
///   transition settles so returning to bitchat does not stall on the cover.
///
/// Panic wipe, privacy-tightening transitions, and per-chat transitions to
/// RAM-only also delete snapshots already stored on disk; this keeps new ones
/// from containing anything worth deleting.
@MainActor
final class PrivacyScreen {
    static let shared = PrivacyScreen()
    static let preMigrationSnapshotCleanupKey = "bitchat.appSwitcherSnapshotCleanupV1Attempted"

    private nonisolated let notificationCenter: NotificationCenter
    private let shouldCover: () -> Bool
    private var sensitiveSurfaceProvider: () -> Bool
    private let windowsProvider: () -> [UIWindow]
    private let onClearSnapshots: () -> Bool

    private var covers: [ObjectIdentifier: UIView] = [:]
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private var lastShouldCover = false
    private var activeSensitiveSurfaceTokens: Set<UUID> = []

    init(
        notificationCenter: NotificationCenter = .default,
        shouldCover: @escaping () -> Bool = { PrivacyModeSettings.shouldHideAppSwitcherScreen() },
        hasSensitiveSurface: @escaping () -> Bool = { false },
        windowsProvider: @escaping () -> [UIWindow] = { PrivacyScreen.allWindows() },
        onClearSnapshots: @escaping () -> Bool = {
            guard !TestEnvironment.isRunningTests else { return true }
            return PrivacyScreen.clearCachedSnapshots()
        }
    ) {
        self.notificationCenter = notificationCenter
        self.shouldCover = shouldCover
        self.sensitiveSurfaceProvider = hasSensitiveSurface
        self.windowsProvider = windowsProvider
        self.onClearSnapshots = onClearSnapshots
    }

    func setSensitiveSurfaceProvider(_ provider: @escaping () -> Bool) {
        sensitiveSurfaceProvider = provider
    }

    func beginSensitiveSurface() -> UUID {
        let token = UUID()
        activeSensitiveSurfaceTokens.insert(token)
        return token
    }

    func endSensitiveSurface(_ token: UUID) {
        activeSensitiveSurfaceTokens.remove(token)
    }

    private var effectiveShouldCover: Bool {
        shouldCover() || sensitiveSurfaceProvider() || !activeSensitiveSurfaceTokens.isEmpty
    }

    deinit {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
    }

    var coveredWindowCount: Int {
        covers.count
    }

    /// Clears cached app-switcher snapshots once after upgrading from builds
    /// where Everyday Mode left the cover off by default. Skipped while the
    /// user has an explicit Everyday opt-out (`shouldCover() == false`) so
    /// their chosen switcher preview is left intact until covering becomes
    /// active again. Only marks the cleanup complete when `onClearSnapshots()`
    /// succeeds so transient filesystem errors are retried on a later launch.
    func clearPreMigrationSnapshotsIfNeeded(in defaults: UserDefaults = .standard) {
        guard shouldCover() else { return }
        guard !defaults.bool(forKey: Self.preMigrationSnapshotCleanupKey) else { return }
        guard onClearSnapshots() else { return }
        defaults.set(true, forKey: Self.preMigrationSnapshotCleanupKey)
    }

    /// Idempotent: repeated calls do not stack observers.
    ///
    /// `queue: nil` is required, not incidental. Passing an `OperationQueue`
    /// would enqueue the handler to run in a later runloop turn, which the
    /// snapshot can beat; with no queue the block runs synchronously on the
    /// thread that posted the notification — the main thread, for UIKit
    /// lifecycle notifications.
    func install() {
        guard observers.isEmpty else { return }
        lastShouldCover = shouldCover()
        observers = [
            notificationCenter.addObserver(
                forName: UIScene.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                nonisolated(unsafe) let sceneObject = notification.object
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let windows = (sceneObject as? UIWindowScene)?.windows ?? self.windowsProvider()
                    self.showIfEnabled(windows: windows)
                }
            },
            notificationCenter.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.showIfEnabled(windows: self.windowsProvider())
                }
            },
            notificationCenter.addObserver(
                forName: UIScene.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                nonisolated(unsafe) let sceneObject = notification.object
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let scene = sceneObject as? UIWindowScene {
                        self.hide(windows: scene.windows)
                    } else {
                        self.hideAll()
                    }
                }
            },
            notificationCenter.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hideAll()
                }
            },
            notificationCenter.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hideAll()
                }
            },
            notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let didTighten = (notification.userInfo?[PrivacyModeSettings.didTightenAppSwitcherPrivacyUserInfoKey] as? Bool) == true
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handlePrivacySettingsChanged(didTighten: didTighten)
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.handlePrivacySettingsChanged(didTighten: didTighten)
                    }
                }
            }
        ]
    }

    /// Deletes iOS app-switcher snapshot images stored inside the app's
    /// container (`Library/SplashBoard/Snapshots` on modern iOS and the legacy
    /// `Library/Caches/Snapshots` directory), continuing past individual item
    /// failures and asking UIKit to ignore any cached launch snapshot.
    ///
    /// - Returns: `true` if every snapshot directory was readable and every
    ///   existing item was removed without error (or no snapshot directories
    ///   existed); `false` if locating `Library`, listing a directory, or
    ///   removing any item failed so callers can retry later.
    @discardableResult
    nonisolated static func clearCachedSnapshots(
        libraryDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        defer {
            if libraryDirectory == nil && !TestEnvironment.isRunningTests {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        UIApplication.shared.ignoreSnapshotOnNextApplicationLaunch()
                    }
                } else {
                    DispatchQueue.main.async {
                        UIApplication.shared.ignoreSnapshotOnNextApplicationLaunch()
                    }
                }
            }
        }

        let resolvedLibraryDir: URL
        if let libraryDirectory {
            resolvedLibraryDir = libraryDirectory
        } else {
            do {
                resolvedLibraryDir = try fileManager.url(
                    for: .libraryDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: false
                )
            } catch {
                SecureLogger.error("Failed to locate Library directory for snapshot cleanup: \(error)", category: .session)
                return false
            }
        }

        let snapshotDirs = [
            resolvedLibraryDir.appendingPathComponent("SplashBoard/Snapshots", isDirectory: true),
            resolvedLibraryDir.appendingPathComponent("Caches/Snapshots", isDirectory: true)
        ]

        var removedAny = false
        var allSucceeded = true
        for snapshotsDir in snapshotDirs {
            guard fileManager.fileExists(atPath: snapshotsDir.path) else { continue }
            let contents: [URL]
            do {
                contents = try fileManager.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil)
            } catch {
                allSucceeded = false
                SecureLogger.error("Failed to list app switcher snapshots in \(snapshotsDir.path): \(error)", category: .session)
                continue
            }
            for item in contents {
                do {
                    try fileManager.removeItem(at: item)
                    removedAny = true
                } catch {
                    allSucceeded = false
                    SecureLogger.error("Failed to clear app switcher snapshot \(item.lastPathComponent) in \(snapshotsDir.path): \(error)", category: .session)
                }
            }
        }

        if removedAny {
            SecureLogger.info("🗑️ Cleared app switcher snapshots", category: .session)
        }
        return allSucceeded
    }

    private func handlePrivacySettingsChanged(didTighten: Bool) {
        let appWideCovering = shouldCover()
        if appWideCovering && (!lastShouldCover || didTighten) {
            _ = onClearSnapshots()
        }
        if !effectiveShouldCover {
            hideAll()
        }
        lastShouldCover = appWideCovering
    }

    private func showIfEnabled(windows: [UIWindow]) {
        guard effectiveShouldCover else { return }
        show(windows: windows)
    }

    private func show(windows: [UIWindow]) {
        for window in windows {
            let key = ObjectIdentifier(window)
            guard covers[key] == nil else { continue }

            // Opaque rather than a blur: blurred large text can stay partly
            // legible, and the snapshot is stored on disk.
            let view = UIView(frame: window.bounds)
            view.backgroundColor = .systemBackground
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

            let label = UILabel()
            label.text = "bitchat"
            label.font = .monospacedSystemFont(ofSize: 22, weight: .medium)
            label.textColor = .secondaryLabel
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor)
            ])

            window.addSubview(view)
            view.layoutIfNeeded()
            covers[key] = view
        }
    }

    private func hide(windows: [UIWindow]) {
        for window in windows {
            let key = ObjectIdentifier(window)
            if let view = covers.removeValue(forKey: key) {
                view.removeFromSuperview()
            }
        }
    }

    private func hideAll() {
        for view in covers.values {
            view.removeFromSuperview()
        }
        covers.removeAll()
    }

    private static func allWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
    }
}
#endif

extension View {
    /// Marks a view as displaying RAM-only or secret material (such as Crew
    /// Radar GPS pins or device-linking PINs) so iOS covers the app-switcher
    /// snapshot while this view is presented, even when app-switcher privacy
    /// is turned off in Everyday Mode.
    func privacySensitiveSurface() -> some View {
        #if os(iOS)
        modifier(PrivacySensitiveSurfaceModifier())
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct PrivacySensitiveSurfaceModifier: ViewModifier {
    @State private var token: UUID?

    func body(content: Content) -> some View {
        content
            .onAppear {
                if token == nil {
                    token = PrivacyScreen.shared.beginSensitiveSurface()
                }
            }
            .onDisappear {
                if let token {
                    PrivacyScreen.shared.endSensitiveSurface(token)
                    self.token = nil
                }
            }
    }
}
#endif
