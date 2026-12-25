//
// ShareViewController.swift
// bitchatShareExtension
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import UIKit
import UniformTypeIdentifiers

/// Modern share extension using UIKit + UTTypes.
/// Avoids deprecated Social framework and SLComposeServiceViewController.
final class ShareViewController: UIViewController {
    // Bundle.main.bundleIdentifier would get the extension's bundleID
    private static let groupID: String = {
        if let configured = (Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        return "group.chat.bitchat"
    }()

    /// The extension's strings in the language chosen in the app, not the
    /// device language. Resolved for each share: iOS can reuse the extension
    /// process after the language changes.
    private struct Strings {
        let nothingToShare: String
        let noShareableContent: String
        let sharedLinkTitleFallback: String
        let savedForReview: String
        let failedToSave: String

        init() {
            let bundle = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil
                ? ExtensionLanguage.bundle(defaults: UserDefaults(suiteName: groupID))
                : Bundle.main
            nothingToShare = String(localized: "share.status.nothing_to_share", bundle: bundle, comment: "Shown when the share extension receives no content")
            noShareableContent = String(localized: "share.status.no_shareable_content", bundle: bundle, comment: "Shown when provided content cannot be shared")
            sharedLinkTitleFallback = String(localized: "share.fallback.shared_link_title", bundle: bundle, comment: "Fallback title when saving a shared link")
            savedForReview = String(localized: "share.status.saved_for_review", bundle: bundle, comment: "Shown after content is staged for review in the main app")
            failedToSave = String(localized: "share.status.failed_to_save", bundle: bundle, comment: "Shown when content cannot be staged for the main app")
        }
    }

    private lazy var strings = Strings()

    private let statusLabel: UILabel = {
        let l = UILabel()
        l.translatesAutoresizingMaskIntoConstraints = false
        let baseDescriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .subheadline)
        let boldDescriptor = baseDescriptor.withSymbolicTraits(.traitBold) ?? baseDescriptor
        l.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: UIFont(descriptor: boldDescriptor, size: 0))
        l.adjustsFontForContentSizeCategory = true
        l.textAlignment = .center
        l.numberOfLines = 0
        l.textColor = .label
        return l
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.trailingAnchor)
        ])
        processShare()
    }

    // MARK: - Processing
    private func processShare() {
        guard let ctx = self.extensionContext,
              let item = ctx.inputItems.first as? NSExtensionItem else {
            finishWithMessage(strings.nothingToShare)
            return
        }

        let contentText = item.attributedContentText?.string ?? ""
        let itemTitle = item.attributedTitle?.string

        // Only treat `attributedContentText` as a URL when the ENTIRE trimmed string
        // is a single valid http(s) URL (never discarding multi-paragraph text that
        // happens to contain an embedded link).
        if let standaloneURL = SharedContentPayload.standaloneWebURL(from: contentText) {
            saveAndFinish(url: standaloneURL, title: itemTitle)
            return
        }

        let providers = item.attachments ?? []
        if providers.isEmpty {
            if !contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveAndFinish(text: contentText)
            } else if let title = itemTitle, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveAndFinish(text: title)
            } else {
                finishWithMessage(strings.noShareableContent)
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            // If `attributedContentText` holds multi-paragraph or non-URL user text,
            // check plain-text attachment first (or preserve `contentText`) when no
            // standalone web URL attachment exists; iterate past any `file://` items.
            let hasMultiLineOrRichText = !contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && contentText.contains(where: { $0.isNewline })
            if hasMultiLineOrRichText {
                self.saveAndFinish(text: contentText)
                return
            }

            if let url = await SharedContentShareExtractor.loadFirstWebURL(from: providers) {
                self.saveAndFinish(url: url, title: itemTitle)
                return
            }

            if let plainText = await SharedContentShareExtractor.loadFirstPlainText(from: providers),
               !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let standaloneURL = SharedContentPayload.standaloneWebURL(from: plainText) {
                    self.saveAndFinish(url: standaloneURL, title: itemTitle)
                } else {
                    self.saveAndFinish(text: plainText)
                }
                return
            }

            if !contentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.saveAndFinish(text: contentText)
            } else if let title = itemTitle, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.saveAndFinish(text: title)
            } else {
                self.finishWithMessage(self.strings.noShareableContent)
            }
        }
    }

    // MARK: - Save + Finish
    private func saveAndFinish(url: URL, title: String?) {
        let resolvedTitle = SharedContentPayload.sanitizeTitle(title)
            ?? SharedContentPayload.sanitizeTitle(url.host)
            ?? SharedContentPayload.sanitizeTitle(strings.sharedLinkTitleFallback)
        let payload = SharedContentPayload(
            kind: .url,
            content: url.absoluteString,
            title: resolvedTitle
        )
        stageAndFinish(payload)
    }

    private func saveAndFinish(text: String) {
        stageAndFinish(.text(text))
    }

    private func stageAndFinish(_ payload: SharedContentPayload) {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.groupID) != nil,
              let defaults = UserDefaults(suiteName: Self.groupID) else {
            finishWithMessage(strings.failedToSave)
            return
        }
        let store = SharedContentStore(defaults: defaults)

        do {
            try store.stage(payload)
            // Staging is not sending. The main app will require a second,
            // destination-labelled confirmation before filling its composer.
            finishWithMessage(strings.savedForReview)
        } catch {
            finishWithMessage(strings.failedToSave)
        }
    }

    private func finishWithMessage(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusLabel.text = msg
            UIAccessibility.post(notification: .announcement, argument: msg)
            // Give VoiceOver extra time to finish speaking before dismissing the extension.
            let delay = UIAccessibility.isVoiceOverRunning
                ? max(TransportConfig.uiShareExtensionDismissDelaySeconds, 4.0)
                : TransportConfig.uiShareExtensionDismissDelaySeconds
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
            }
        }
    }
}
