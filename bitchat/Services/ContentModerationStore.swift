//
// ContentModerationStore.swift
// bitchat
//
// Local on-device content moderation store for App Store Guideline 1.2
// compliance across decentralized public surfaces (Place Feed, Place Threads,
// Home Feed, offline Mesh Board Notices, and Public Mesh/Geohash chat).
//
// Privacy invariants:
// - 100% local: reporting/hiding never transmits analytics or leaks identity.
// - Respects PrivacyModeSettings: persisted in Everyday Mode when local
//   persistence is enabled, kept strictly in RAM in Stealth / RAM-only Mode.
// - Synchronously wiped on panic wipe and identity replacement.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation

enum ContentReportReason: String, CaseIterable, Identifiable, Sendable {
    case spam
    case abuse
    case illegal

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .spam:
            return String(
                localized: "moderation.report.reason.spam",
                defaultValue: "Spam",
                comment: "Report reason option for spam content"
            )
        case .abuse:
            return String(
                localized: "moderation.report.reason.abuse",
                defaultValue: "Harassment or Abuse",
                comment: "Report reason option for harassing or abusive content"
            )
        case .illegal:
            return String(
                localized: "moderation.report.reason.illegal",
                defaultValue: "Illegal or Objectionable Content",
                comment: "Report reason option for illegal or objectionable content"
            )
        }
    }
}

@MainActor
final class ContentModerationStore: ObservableObject {
    static let shared = ContentModerationStore()

    static let reportedContentDefaultsKey = "bitchat.moderation.reportedContentIDs"
    static let blockedBoardAuthorsDefaultsKey = "bitchat.moderation.blockedBoardAuthors"
    static let maxReportedContentIDs = 1_000
    static let maxBlockedBoardAuthors = 500

    @Published private(set) var reportedContentIDs: Set<String> = []
    @Published private(set) var blockedBoardAuthorKeys: Set<String> = []
    @Published private(set) var revision: UInt64 = 0

    private var orderedReportedIDs: [String] = []
    private var orderedBlockedBoardAuthors: [String] = []
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter

        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            loadFromDefaults()
        } else {
            defaults.removeObject(forKey: Self.reportedContentDefaultsKey)
            defaults.removeObject(forKey: Self.blockedBoardAuthorsDefaultsKey)
        }

        privacyModeObserver = notificationCenter.addObserver(
            forName: PrivacyModeSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePrivacyModeChanged()
            }
        }
    }

    deinit {
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
    }

    func reportAndHideContent(id: String, reason: ContentReportReason) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !reportedContentIDs.contains(trimmed) {
            orderedReportedIDs.append(trimmed)
            if orderedReportedIDs.count > Self.maxReportedContentIDs {
                let overflow = orderedReportedIDs.count - Self.maxReportedContentIDs
                orderedReportedIDs.removeFirst(overflow)
            }
            reportedContentIDs = Set(orderedReportedIDs)
            revision &+= 1
            persistIfAllowed()
        }
        SecureLogger.info(
            "Content reported and hidden locally (reason=\(reason.rawValue), id=\(trimmed.prefix(12))…)",
            category: .security
        )
    }

    func isContentHidden(_ id: String) -> Bool {
        reportedContentIDs.contains(id)
    }

    func blockBoardAuthor(signingKeyHex: String) {
        let normalized = signingKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        guard !blockedBoardAuthorKeys.contains(normalized) else { return }
        orderedBlockedBoardAuthors.append(normalized)
        if orderedBlockedBoardAuthors.count > Self.maxBlockedBoardAuthors {
            let overflow = orderedBlockedBoardAuthors.count - Self.maxBlockedBoardAuthors
            orderedBlockedBoardAuthors.removeFirst(overflow)
        }
        blockedBoardAuthorKeys = Set(orderedBlockedBoardAuthors)
        revision &+= 1
        persistIfAllowed()
        SecureLogger.info(
            "Blocked offline mesh board author \(normalized.prefix(8))…",
            category: .security
        )
    }

    func isBoardAuthorBlocked(_ signingKeyHex: String) -> Bool {
        blockedBoardAuthorKeys.contains(signingKeyHex.lowercased())
    }

    /// Removes persisted moderation entries when switching to Stealth or RAM-only mode
    /// while preserving in-session hides/blocks until app termination or panic wipe.
    func clearPersistedData() {
        defaults.removeObject(forKey: Self.reportedContentDefaultsKey)
        defaults.removeObject(forKey: Self.blockedBoardAuthorsDefaultsKey)
    }

    /// Synchronously erases both in-memory and persisted moderation state.
    func resetForPanic() {
        orderedReportedIDs.removeAll(keepingCapacity: false)
        orderedBlockedBoardAuthors.removeAll(keepingCapacity: false)
        reportedContentIDs.removeAll(keepingCapacity: false)
        blockedBoardAuthorKeys.removeAll(keepingCapacity: false)
        revision &+= 1
        clearPersistedData()
    }

    private func handlePrivacyModeChanged() {
        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            persistIfAllowed()
        } else {
            clearPersistedData()
        }
    }

    private func loadFromDefaults() {
        if let savedReported = defaults.stringArray(forKey: Self.reportedContentDefaultsKey) {
            var seen: Set<String> = []
            var deduped: [String] = []
            for entry in savedReported.suffix(Self.maxReportedContentIDs) {
                if !entry.isEmpty, seen.insert(entry).inserted {
                    deduped.append(entry)
                }
            }
            orderedReportedIDs = deduped
            reportedContentIDs = seen
        }
        if let savedAuthors = defaults.stringArray(forKey: Self.blockedBoardAuthorsDefaultsKey) {
            var seen: Set<String> = []
            var deduped: [String] = []
            for entry in savedAuthors.suffix(Self.maxBlockedBoardAuthors) {
                let normalized = entry.lowercased()
                if !normalized.isEmpty, seen.insert(normalized).inserted {
                    deduped.append(normalized)
                }
            }
            orderedBlockedBoardAuthors = deduped
            blockedBoardAuthorKeys = seen
        }
    }

    private func persistIfAllowed() {
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) else {
            clearPersistedData()
            return
        }
        if orderedReportedIDs.isEmpty {
            defaults.removeObject(forKey: Self.reportedContentDefaultsKey)
        } else {
            defaults.set(orderedReportedIDs, forKey: Self.reportedContentDefaultsKey)
        }
        if orderedBlockedBoardAuthors.isEmpty {
            defaults.removeObject(forKey: Self.blockedBoardAuthorsDefaultsKey)
        } else {
            defaults.set(orderedBlockedBoardAuthors, forKey: Self.blockedBoardAuthorsDefaultsKey)
        }
    }
}
