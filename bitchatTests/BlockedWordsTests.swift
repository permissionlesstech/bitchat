//
// BlockedWordsTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

@Suite struct BlockedWordsMatchTests {

    private static let now = Date(timeIntervalSince1970: 1_766_400_000)

    private func verdict(words: [String], content: String, isText: Bool = true) -> SpamVerdict {
        let filter = SpamFilter(clock: { Self.now })
        filter.blockedWords = words
        return filter.check(senderKey: "a", messageID: "1", content: content, timestamp: Self.now, isText: isText)
    }

    @Test func hidesTheWordFromANewSenderEachTime() {
        var now = Self.now
        let filter = SpamFilter(clock: { now })
        filter.blockedWords = ["example"]
        let texts = [
            "cheap phones today at example.com",
            "my sister got a job through EXAMPLE.com last week",
            "anyone tried example[.]com yet? it paid me twice",
            "lost my keys near the park, also see example . com"
        ]
        for (index, text) in texts.enumerated() {
            now = now.addingTimeInterval(300)
            let verdict = filter.check(senderKey: "nostr:\(index)", messageID: "\(index)", content: text, timestamp: now)
            #expect(verdict == .blockedWord, "\(text)")
            #expect(filter.wasHidden(messageID: "\(index)"))
        }
    }

    @Test(arguments: [
        "visit ex\u{200B}ample now",
        "visit ｅｘａｍｐｌｅ now",
        "visit 𝐞𝐱𝐚𝐦𝐩𝐥𝐞 now",
        "visit e\u{0301}xa\u{0336}mple now",
        "visit www.myexamples.net now"
    ])
    func seesThroughDisguises(content: String) {
        #expect(verdict(words: ["Example"], content: content) == .blockedWord)
    }

    @Test func foldsTheListedWordToo() {
        #expect(verdict(words: ["  ÉXAMPLE  "], content: "visit example now") == .blockedWord)
        #expect(verdict(words: ["free   coins"], content: "get free\ncoins here") == .blockedWord)
    }

    @Test func leavesOtherMessagesAlone() {
        #expect(verdict(words: ["example"], content: "see you at the park") == .allowed)
        #expect(verdict(words: [], content: "visit example now") == .allowed)
        #expect(verdict(words: ["example"], content: "") == .allowed)
    }

    @Test(arguments: ["", "   ", "\u{200B}\u{200B}"])
    func aWordWithNoVisibleCharacterMatchesNothing(word: String) {
        #expect(verdict(words: [word], content: "see you at the park") == .allowed)
    }

    /// In these scripts a mark makes another word, so it must not be ignored
    /// the way an accent on a Latin letter is.
    @Test(arguments: [
        ("パス", "次のバスで行きます"),
        ("काम", "आज कम लोग हैं"),
        ("ไม้", "วันนี้ไม่ไป")
    ])
    func marksThatMakeAnotherWordCount(word: String, content: String) {
        #expect(verdict(words: [word], content: content) == .allowed)
        #expect(verdict(words: [word], content: "\(content) \(word)") == .blockedWord)
    }

    /// Split into marks and letters, the start of the longer word equals the listed one.
    @Test(arguments: [
        ("パス", "新しいパズルを買った"),
        ("かき", "かぎを忘れた"),
        ("사라", "그 사람을 봤어")
    ])
    func aWordIsNotFoundInsideAnotherKanaOrSyllable(word: String, content: String) {
        #expect(verdict(words: [word], content: content) == .allowed)
        #expect(verdict(words: [word], content: "\(content) \(word)") == .blockedWord)
        #expect(verdict(words: [word], content: word.decomposedStringWithCanonicalMapping) == .blockedWord)
    }

    @Test func halfwidthKanaAndSingleHangulLettersMatchTheWord() {
        #expect(verdict(words: ["パス"], content: "ﾊﾟｽです") == .blockedWord)
        #expect(verdict(words: ["사기"], content: "ㅅㅏㄱㅣ") == .blockedWord)
    }

    @Test func decorationDoesNotHideAWordInAnyScript() {
        #expect(verdict(words: ["発票"], content: "発\u{0336}票\u{FE0F}あります") == .blockedWord)
        #expect(verdict(words: ["سلام"], content: "سَلَام عليكم") == .blockedWord)
    }

    /// Long enough to pass `maxAnalyzedLength`, short enough for the character bucket.
    @Test func paddingInFrontDoesNotHideTheWord() {
        let padding = (0..<230).map { "\($0 * 7919 % 1000)" }.joined(separator: " ")
        let latin = padding + " " + String(repeating: "xyz ", count: 40) + "example"
        #expect((1_001...1_200).contains(latin.unicodeScalars.count))
        #expect(verdict(words: ["example"], content: latin) == .blockedWord)

        // One Hangul syllable splits into two or three letters.
        let hangul = String(String.UnicodeScalarView((0..<1_100).compactMap { Unicode.Scalar(0xAC00 + $0 * 7) })) + " 사기"
        #expect(verdict(words: ["사기"], content: hangul) == .blockedWord)

        // One squared word such as "㌕" becomes up to six letters and marks.
        var seed: UInt32 = 1
        let squared = (0..<1_190).compactMap { _ -> Unicode.Scalar? in
            seed = seed &* 1_103_515_245 &+ 12_345
            return Unicode.Scalar(0x3300 + (seed >> 16) % 88)
        }
        #expect(verdict(words: ["example"], content: String(String.UnicodeScalarView(squared)) + " example") == .blockedWord)
    }

    /// No character becomes longer than "ﷺ", which folds to 18 letters and spaces.
    @Test func theLongestFoldedTextKeepsItsLastWord() {
        let capacity = Int(SpamFilterConfig().characterBucket.capacity)
        let word = " example"
        let folded = SpamFilter.foldForWords(String(repeating: "ﷺ", count: capacity - word.count) + word)
        #expect(folded.count == (capacity - word.count) * 18 + word.count)
        #expect(folded.suffix(word.count) == SpamFilter.foldForWords("a" + word).suffix(word.count))
    }

    @Test func aMessageTooLongForTheCharacterBucketKeepsThatVerdict() {
        let long = (0..<400).map { "\($0 * 7919 % 1000)" }.joined(separator: " ") + " example"
        #expect(long.unicodeScalars.count > 1_200)
        #expect(verdict(words: ["example"], content: long) == .characterRate)
    }

    @Test func attachmentsAndReactionsAreNotText() {
        #expect(verdict(words: ["example"], content: "[image] example.jpg", isText: false) == .allowed)
        #expect(verdict(words: ["react"], content: "[react:12345678:👍]") == .allowed)
    }

    @Test func hiddenMessagesSpendNoTokens() {
        let filter = SpamFilter(clock: { Self.now })
        filter.blockedWords = ["example"]
        let texts = ["apple", "bridge", "candle", "dolphin", "engine", "forest"]
        for (index, text) in texts.enumerated() {
            let verdict = filter.check(senderKey: "a", messageID: "b\(index)", content: "\(text) example", timestamp: Self.now)
            #expect(verdict == .blockedWord)
        }
        #expect(filter.check(senderKey: "a", messageID: "c", content: "garden", timestamp: Self.now) == .allowed)
    }

    @Test func theListFollowsTheFilterToggleAndSurvivesAReset() {
        let filter = SpamFilter(clock: { Self.now })
        filter.blockedWords = ["example"]
        filter.enabled = false
        #expect(filter.check(senderKey: "a", messageID: "1", content: "example", timestamp: Self.now) == .allowed)
        filter.enabled = true
        filter.reset()
        #expect(filter.check(senderKey: "a", messageID: "2", content: "example", timestamp: Self.now) == .blockedWord)
    }
}

@Suite struct BlockedWordsSettingsTests {

    private let filter = SpamFilter()
    private let defaults: UserDefaults = {
        let suite = "BlockedWordsSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }()

    private var saved: [String] { SpamFilterSettings.savedBlockedWords(in: defaults) }

    private func add(_ word: String) {
        SpamFilterSettings.addBlockedWord(word, in: defaults, filter: filter)
    }

    @Test func addAndRemoveApplyAtOnceAndPersist() {
        add("  Example ")
        add("coins")
        #expect(filter.blockedWords == ["Example", "coins"])
        #expect(saved == ["Example", "coins"])

        SpamFilterSettings.removeBlockedWord("Example", in: defaults, filter: filter)
        #expect(filter.blockedWords == ["coins"])
        #expect(saved == ["coins"])
    }

    @Test func rejectsEmptyAndRepeatedWords() {
        add("example")
        add("   ")
        add("\u{200B}")
        add("ÉXAMPLE")
        #expect(filter.blockedWords == ["example"])
        #expect(saved == ["example"])
    }

    @Test func theListAndEachWordAreBounded() {
        add(String(repeating: "ab", count: SpamFilterSettings.maxBlockedWordLength))
        #expect(filter.blockedWords.first?.count == SpamFilterSettings.maxBlockedWordLength)
        for index in 0..<(SpamFilterSettings.maxBlockedWords + 5) { add("word\(index)") }
        #expect(filter.blockedWords.count == SpamFilterSettings.maxBlockedWords)
        #expect(saved.count == SpamFilterSettings.maxBlockedWords)
    }

    @Test func wordsTypedInStealthNeverReachTheDisk() {
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        add("secret")
        #expect(filter.blockedWords == ["secret"])
        #expect(saved.isEmpty)

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: NotificationCenter())
        add("later")
        #expect(filter.blockedWords == ["secret", "later"])
        #expect(saved == ["later"])
    }

    @Test func turningHistoryOffDeletesTheSavedListAndKeepsTheRunningOne() {
        add("example")
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        #expect(saved.isEmpty)
        #expect(filter.blockedWords == ["example"])

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: NotificationCenter())
        add("coins")
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: NotificationCenter())
        #expect(saved.isEmpty)
        #expect(filter.blockedWords == ["example", "coins"])
    }

    @Test func panicResetDeletesTheListEverywhere() {
        add("example")
        SpamFilterSettings.reset(in: defaults, filter: filter)
        #expect(saved.isEmpty)
        #expect(filter.blockedWords.isEmpty)
        #expect(filter.check(senderKey: "a", messageID: "1", content: "example", timestamp: Date()) == .allowed)
    }
}
