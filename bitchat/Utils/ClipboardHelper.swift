//
// ClipboardHelper.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#elseif os(macOS)
import AppKit
#endif

@MainActor
enum ClipboardHelper {
    /// Auto-expire copied messages, fingerprints, and tokens after two minutes
    /// and keep clipboard entries strictly local to this device so Universal
    /// Clipboard / Handoff never broadcasts them to nearby Apple devices.
    static let expirationInterval: TimeInterval = 120

    #if os(macOS)
    private static let macController = MacClipboardController(
        pasteboard: NSPasteboard.general,
        expirationInterval: expirationInterval,
        now: { ContinuousClock.now },
        wakeCenter: NSWorkspace.shared.notificationCenter,
        appCenter: NotificationCenter.default,
        scheduleAfter: { delay, workItem in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    )
    #endif

    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: text]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(expirationInterval)
            ]
        )
        #elseif os(macOS)
        macController.copy(text)
        #endif
    }

    static func clearForPanic() {
        #if os(iOS)
        UIPasteboard.general.items = []
        #elseif os(macOS)
        macController.clearForPanic()
        #endif
    }
}

#if os(macOS)
protocol MacClipboardPasteboard: AnyObject {
    var changeCount: Int { get }
    func prepareForNewContents(with options: NSPasteboard.ContentsOptions) -> Int
    @discardableResult func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
    @discardableResult func setData(_ data: Data?, forType dataType: NSPasteboard.PasteboardType) -> Bool
    @discardableResult func clearContents() -> Int
}

extension NSPasteboard: MacClipboardPasteboard {}

@MainActor
final class MacClipboardController {
    private struct PendingExpiration {
        let changeCount: Int
        let expiresAt: ContinuousClock.Instant
        let workItem: DispatchWorkItem
    }

    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let pasteboard: any MacClipboardPasteboard
    private let expirationInterval: TimeInterval
    private let now: () -> ContinuousClock.Instant
    private let scheduleAfter: @MainActor (TimeInterval, DispatchWorkItem) -> Void
    private var pending: PendingExpiration?
    private nonisolated(unsafe) var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(
        pasteboard: any MacClipboardPasteboard,
        expirationInterval: TimeInterval,
        now: @escaping () -> ContinuousClock.Instant,
        wakeCenter: NotificationCenter,
        appCenter: NotificationCenter,
        scheduleAfter: @escaping @MainActor (TimeInterval, DispatchWorkItem) -> Void
    ) {
        self.pasteboard = pasteboard
        self.expirationInterval = expirationInterval
        self.now = now
        self.scheduleAfter = scheduleAfter
        observers = [
            (
                wakeCenter,
                wakeCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleSystemEvent(forceExpire: false) }
                }
            ),
            (
                appCenter,
                appCenter.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleSystemEvent(forceExpire: true) }
                }
            )
        ]
    }

    deinit {
        for (center, observer) in observers {
            center.removeObserver(observer)
        }
    }

    func copy(_ text: String) {
        clearPending()
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setData(Data(), forType: Self.transientType)
        pasteboard.setData(Data(), forType: Self.concealedType)
        pasteboard.setString(text, forType: .string)
        schedule(
            changeCount: changeCount,
            expiresAt: now().advanced(by: .seconds(expirationInterval)),
            after: expirationInterval
        )
    }

    func clearForPanic() {
        clearPending()
        pasteboard.clearContents()
    }

    private func schedule(changeCount: Int, expiresAt: ContinuousClock.Instant, after delay: TimeInterval) {
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.expireIfUnchanged(expectedChangeCount: changeCount)
            }
        }
        pending = PendingExpiration(changeCount: changeCount, expiresAt: expiresAt, workItem: workItem)
        scheduleAfter(delay, workItem)
    }

    private func clearPending() {
        pending?.workItem.cancel()
        pending = nil
    }

    private func expireIfUnchanged(expectedChangeCount: Int) {
        pending = nil
        if pasteboard.changeCount == expectedChangeCount {
            pasteboard.clearContents()
        }
    }

    private func handleSystemEvent(forceExpire: Bool) {
        guard let active = pending else { return }
        clearPending()
        guard pasteboard.changeCount == active.changeCount else { return }
        let current = now()
        if forceExpire || current >= active.expiresAt {
            pasteboard.clearContents()
        } else {
            let delta = current.duration(to: active.expiresAt).components
            let remaining = TimeInterval(delta.seconds) + TimeInterval(delta.attoseconds) * 1e-18
            schedule(changeCount: active.changeCount, expiresAt: active.expiresAt, after: remaining)
        }
    }
}
#endif
