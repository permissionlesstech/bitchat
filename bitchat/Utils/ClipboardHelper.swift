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
    /// (on macOS while bitchat remains running) and keep clipboard entries
    /// strictly local to this device so Universal Clipboard / Handoff never
    /// broadcasts them to nearby Apple devices.
    static let expirationInterval: TimeInterval = 120

    #if os(macOS)
    private static let macController = MacClipboardController(pasteboard: .general)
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
@MainActor
final class MacClipboardController {
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let pasteboard: NSPasteboard
    private let sleep: @MainActor @Sendable (Duration) async -> Void
    private(set) var pendingTask: Task<Void, Never>?

    init(
        pasteboard: NSPasteboard,
        sleep: @escaping @MainActor @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.pasteboard = pasteboard
        self.sleep = sleep
    }

    func copy(_ text: String) {
        clearPending()
        let changeCount = pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setData(Data(), forType: Self.transientType)
        pasteboard.setData(Data(), forType: Self.concealedType)
        pasteboard.setString(text, forType: .string)
        let sleep = sleep
        pendingTask = Task { @MainActor [weak self] in
            await sleep(.seconds(ClipboardHelper.expirationInterval))
            guard !Task.isCancelled, let self else { return }
            self.pendingTask = nil
            guard self.pasteboard.changeCount == changeCount else { return }
            self.pasteboard.clearContents()
        }
    }

    func clearForPanic() {
        clearPending()
        pasteboard.clearContents()
    }

    private func clearPending() {
        pendingTask?.cancel()
        pendingTask = nil
    }
}
#endif
