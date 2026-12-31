//
// SpamFilterSettings.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// The user's choices for `SpamFilter.shared`: on or off (on by default), and
/// the words that hide a public message.
enum SpamFilterSettings {
    private static let enabledKey = "spamFilter.enabled"
    private static let blockedWordsKey = "spamFilter.blockedWords"

    /// Every message is searched for every word, so the list is bounded.
    static let maxBlockedWords = 50
    static let maxBlockedWordLength = 100

    static let blockedWordsDidChange = Notification.Name("bitchat.blockedWordsDidChange")

    static var isEnabled: Bool {
        get { isEnabled(in: .standard) }
        set { setEnabled(newValue, in: .standard, filter: .shared) }
    }

    /// Store-injecting forms, so tests can assert the default and both settings
    /// without touching the shared preferences other tests read.
    static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults, filter: SpamFilter) {
        guard isEnabled(in: defaults) != enabled || filter.enabled != enabled else { return }
        defaults.set(enabled, forKey: enabledKey)
        filter.enabled = enabled
        // Start from a clean slate so budgets don't carry over from before the toggle.
        filter.reset()
    }

    /// The words on disk. `SpamFilter.blockedWords` is the full list: words
    /// added while private history is off stay in memory only.
    static func savedBlockedWords(in defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: blockedWordsKey) ?? []
    }

    /// Ignores a word that is empty, already listed, or over the limit.
    static func addBlockedWord(_ rawValue: String, in defaults: UserDefaults = .standard, filter: SpamFilter = .shared) {
        let word = String(rawValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxBlockedWordLength))
        let folded = SpamFilter.foldForWords(word)
        let current = filter.blockedWords
        guard !folded.isEmpty,
              current.count < maxBlockedWords,
              !current.contains(where: { SpamFilter.foldForWords($0) == folded })
        else { return }
        filter.blockedWords = current + [word]
        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            defaults.set(savedBlockedWords(in: defaults) + [word], forKey: blockedWordsKey)
        }
        NotificationCenter.default.post(name: blockedWordsDidChange, object: nil)
    }

    static func removeBlockedWord(_ word: String, in defaults: UserDefaults = .standard, filter: SpamFilter = .shared) {
        filter.blockedWords.removeAll { $0 == word }
        defaults.set(savedBlockedWords(in: defaults).filter { $0 != word }, forKey: blockedWordsKey)
        NotificationCenter.default.post(name: blockedWordsDidChange, object: nil)
    }

    /// Called when private history is turned off. The words stay in memory
    /// until the app quits.
    static func deleteSavedBlockedWords(in defaults: UserDefaults) {
        defaults.removeObject(forKey: blockedWordsKey)
    }

    /// Panic-wipe hook: restores the default, deletes the blocked words and
    /// forgets the recent message text and sender keys the filter keeps for
    /// its repeat checks.
    static func reset(in defaults: UserDefaults = .standard, filter: SpamFilter = .shared) {
        defaults.removeObject(forKey: enabledKey)
        deleteSavedBlockedWords(in: defaults)
        filter.enabled = isEnabled(in: defaults)
        filter.blockedWords = []
        filter.reset()
        NotificationCenter.default.post(name: blockedWordsDidChange, object: nil)
    }
}
