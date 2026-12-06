//
// SpamFilterTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Ported from bitchat-android's `SpamFilterTest`, so both apps hide the same messages.
@Suite struct SpamFilterTests {

    /// Deterministic clock and word source shared by one test.
    private final class Harness {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var nextID = 0
        var rng = SplitMix64(seed: 7)
        lazy var filter = SpamFilter(clock: { [unowned self] in self.now })

        func send(
            _ content: String? = nil,
            sender: String = "alice",
            timestamp: Date? = nil,
            id: String? = nil
        ) -> SpamVerdict {
            defer { nextID += 1 }
            return filter.check(
                senderKey: sender,
                messageID: id ?? "m\(nextID)",
                content: content ?? prose(),
                timestamp: timestamp ?? now
            )
        }

        /// Unrelated synthetic words, so only the rule under test can fire.
        func prose(_ length: Int = 40) -> String {
            var text = ""
            while text.count < length {
                if !text.isEmpty { text.append(" ") }
                for _ in 0..<Int.random(in: 2..<8, using: &rng) {
                    text.append(randomLetter())
                }
            }
            return String(text.prefix(length))
        }

        func randomLetter() -> Character {
            let offset: Int = Int.random(in: 0..<26, using: &rng)
            return Character(Unicode.Scalar(UInt8(97 + offset)))
        }

        func advance(seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }

        func ago(_ seconds: TimeInterval) -> Date {
            now.addingTimeInterval(-seconds)
        }
    }

    // MARK: - Message bucket

    @Test func sixthMessageInABurstIsShownAndSeventhIsHidden() {
        let h = Harness()
        for _ in 0..<6 { #expect(h.send() == .allowed) }
        #expect(h.send() == .messageRate)
    }

    @Test func messageBudgetRefillsOneTokenEveryTenSeconds() {
        let h = Harness()
        for _ in 0..<6 { _ = h.send() }
        h.advance(seconds: 9)
        #expect(h.send() == .messageRate)
        h.advance(seconds: 1)
        #expect(h.send() == .allowed)
        #expect(h.send() == .messageRate)
    }

    @Test func hiddenMessagesDoNotDrainTheBudgetOfAFloodingSender() {
        let h = Harness()
        var shown = 0
        for _ in 0..<120 {
            if h.send() == .allowed { shown += 1 }
            h.advance(seconds: 1)
        }
        // A burst of 6, then one every 10 seconds for the remaining two minutes.
        #expect(shown == 6 + 11)
    }

    // MARK: - Character bucket

    @Test func characterBudgetAllowsTwelveHundredCharactersPerMinute() {
        let h = Harness()
        #expect(h.send(h.prose(600)) == .allowed)
        #expect(h.send(h.prose(600)) == .allowed)
        #expect(h.send(h.prose(20)) == .characterRate)
        h.advance(seconds: 2)
        #expect(h.send(h.prose(20)) == .allowed)
    }

    @Test func messageLongerThanTheCharacterBudgetIsHidden() {
        let h = Harness()
        #expect(h.send(h.prose(1201)) == .characterRate)
    }

    @Test func charactersAreCountedAsScalars() {
        let h = Harness()
        let sentence = (0..<1200).map { i -> String in
            i % 3 == 0 ? "😀" : String(h.randomLetter())
        }.joined()
        #expect(h.send(sentence) == .allowed)
    }

    // MARK: - Link bucket

    @Test func thirdLinkWithinAMinuteIsHidden() {
        let h = Harness()
        #expect(h.send("see https://example.org/a for details") == .allowed)
        #expect(h.send("mirror at www.example.net too") == .allowed)
        #expect(h.send("and example.com/promo as well") == .linkRate)
        #expect(h.send("no link in this one at all") == .allowed)
        h.advance(seconds: 30)
        #expect(h.send("ok one more https://example.org/b") == .allowed)
    }

    @Test func messageWithThreeLinksIsHiddenEvenForAFreshSender() {
        let h = Harness()
        #expect(h.send("https://alpha.example/one and bravo.example plus www.charlie.example/three") == .linkRate)
    }

    @Test func linkCounterIgnoresEmailAddressesAndAbbreviations() {
        #expect(LinkCounter.count("mail me at someone@example.com e.g. today") == 0)
        #expect(LinkCounter.count("pi is 3.14, version v1.2.3") == 0)
        #expect(LinkCounter.count("https://a.example/x, www.b.example and c.example.") == 3)
    }

    // MARK: - Repeated messages

    @Test func thirdCopyOfAMessageWithinTenMinutesIsHidden() {
        let h = Harness()
        let text = "anyone near the north gate tonight?"
        #expect(h.send(text) == .allowed)
        h.advance(seconds: 60)
        #expect(h.send(text) == .allowed)
        h.advance(seconds: 60)
        #expect(h.send(text) == .repeatedMessage)
    }

    @Test func nearCopiesWithAChangingSuffixCountAsRepeats() {
        let h = Harness()
        #expect(h.send("FREE SATS at the link below 101") == .allowed)
        h.advance(seconds: 20)
        #expect(h.send("free sats at the link below 202") == .allowed)
        h.advance(seconds: 20)
        #expect(h.send("free  sats at the link below 303") == .repeatedMessage)
    }

    @Test func repeatsSpreadBeyondTheHistoryWindowAreAllowed() {
        let h = Harness()
        let text = "good morning everyone, coffee anyone?"
        _ = h.send(text)
        h.advance(seconds: 11 * 60)
        _ = h.send(text)
        h.advance(seconds: 11 * 60)
        #expect(h.send(text) == .allowed)
    }

    @Test func shortRepliesMayRepeatFreely() {
        let h = Harness()
        for _ in 0..<5 {
            #expect(h.send("lol yes") == .allowed)
            h.advance(seconds: 10)
        }
    }

    // MARK: - Repeated characters

    @Test func messageRepeatingACharacterIsHidden() {
        let h = Harness()
        #expect(h.send(String(repeating: "A", count: 40)) == .repeatedCharacters)
        #expect(h.send("hey " + String(repeating: "!", count: 60)) == .repeatedCharacters)
    }

    @Test func messageRepeatingAPhraseIsHidden() {
        let h = Harness()
        #expect(h.send(String(repeating: "buy now ", count: 6)) == .repeatedCharacters)
    }

    @Test func ordinaryLongSentenceIsNotMistakenForRepetition() {
        let h = Harness()
        let text = "The market by the old bridge opens at nine, bring cash because the card reader is flaky."
        #expect(RepetitionDetector.selfSimilarity(RepetitionDetector.normalize(text, maxLength: 1000)) < 0.3)
        #expect(h.send(text) == .allowed)
    }

    // MARK: - Senders, duplicates, timestamps

    @Test func sendersHaveIndependentBudgets() {
        let h = Harness()
        for _ in 0..<6 { _ = h.send(sender: "alice") }
        #expect(h.send(sender: "alice") == .messageRate)
        #expect(h.send(sender: "bob") == .allowed)
    }

    @Test func sameMessageIDArrivingTwiceIsJudgedOnce() {
        let h = Harness()
        for _ in 0..<5 { _ = h.send() }
        #expect(h.send(id: "dup") == .allowed)
        #expect(h.send(id: "dup") == .allowed)
        #expect(h.send() == .messageRate)
    }

    @Test func backfilledHistoryDeliveredNewestFirstIsShown() {
        let h = Harness()
        // Ten messages, one per minute over the last ten minutes, arriving in one burst.
        let verdicts = (0..<10).map { minutesAgo in h.send(timestamp: h.ago(Double(minutesAgo) * 60)) }
        #expect(verdicts.allSatisfy { $0 == .allowed })
    }

    @Test func backfilledBurstIsStillRateLimitedOnItsOwnTimestamps() {
        let h = Harness()
        let start = h.ago(5 * 60)
        let verdicts = (0..<10).map { h.send(timestamp: start.addingTimeInterval(Double($0))) }
        #expect(verdicts.filter { $0 == .allowed }.count == 6)
    }

    @Test func backfillCannotBeSqueezedInBetweenAlreadyShownMessages() {
        let h = Harness()
        for _ in 0..<6 { _ = h.send(timestamp: h.ago(60)) }
        // A message claiming to be from just before the burst would overdraw the bucket.
        #expect(h.send(timestamp: h.ago(61)) == .messageRate)
    }

    @Test func timestampsOlderThanTheBackdateWindowAreClamped() {
        let h = Harness()
        // Spreading fake timestamps over days must not buy extra budget.
        let verdicts = (0..<10).map { h.send(timestamp: h.ago(Double(10 - $0) * 86_400)) }
        #expect(verdicts.filter { $0 == .allowed }.count == 6)
    }

    @Test func futureTimestampsAreClampedToNow() {
        let h = Harness()
        let verdicts = (0..<10).map { h.send(timestamp: h.now.addingTimeInterval(Double($0) * 60)) }
        #expect(verdicts.filter { $0 == .allowed }.count == 6)
    }

    // MARK: - Settings

    @Test func disabledFilterAllowsEverything() {
        let h = Harness()
        h.filter.enabled = false
        for _ in 0..<20 { #expect(h.send(String(repeating: "A", count: 40)) == .allowed) }
    }

    @Test func limitsAreConfigurable() {
        let h = Harness()
        var config = SpamFilterConfig()
        config.messageBucket = TokenBucketConfig(capacity: 2, refillPerSecond: 1)
        let strict = SpamFilter(config: config, clock: { h.now })
        #expect(strict.check(senderKey: "a", messageID: "1", content: h.prose(), timestamp: h.now) == .allowed)
        #expect(strict.check(senderKey: "a", messageID: "2", content: h.prose(), timestamp: h.now) == .allowed)
        #expect(strict.check(senderKey: "a", messageID: "3", content: h.prose(), timestamp: h.now) == .messageRate)
        h.advance(seconds: 1)
        #expect(strict.check(senderKey: "a", messageID: "4", content: h.prose(), timestamp: h.now) == .allowed)
    }

    @Test func spamIsHidden() {
        let h = Harness()
        let messages = (1...7).map {
            BitchatMessage(id: "h\($0)", sender: "flooder", content: "hi \($0)", timestamp: h.now, isRelay: false)
        }
        #expect(messages.map { h.filter.shouldHide($0, senderKey: "flooder") } == [false, false, false, false, false, false, true])
    }

    @Test func changingLimitsStartsEverySenderWithAFullBudget() {
        let h = Harness()
        for _ in 0..<6 { _ = h.send() }
        #expect(h.send() == .messageRate)

        var config = SpamFilterConfig()
        config.messageBucket.capacity = 10
        h.filter.config = config

        for _ in 0..<10 { #expect(h.send() == .allowed) }
        #expect(h.send() == .messageRate)
    }

    @Test func resetForgetsEverySender() {
        let h = Harness()
        for _ in 0..<6 { _ = h.send() }
        #expect(h.send() == .messageRate)
        h.filter.reset()
        #expect(h.send() == .allowed)
    }

    @Test func forgetsLeastRecentlyActiveSendersBeyondTheLimit() {
        let h = Harness()
        var config = SpamFilterConfig()
        config.maxTrackedSenders = 4
        let filter = SpamFilter(config: config, clock: { h.now })
        for i in 0..<6 {
            _ = filter.check(senderKey: "alice", messageID: "a\(i)", content: h.prose(), timestamp: h.now)
        }
        #expect(filter.check(senderKey: "alice", messageID: "a6", content: h.prose(), timestamp: h.now) == .messageRate)
        // Five other senders push alice out; she comes back with a full budget.
        for i in 0..<5 {
            _ = filter.check(senderKey: "user\(i)", messageID: "u\(i)", content: h.prose(), timestamp: h.now)
        }
        #expect(filter.check(senderKey: "alice", messageID: "a7", content: h.prose(), timestamp: h.now) == .allowed)
    }

    // MARK: - Attachments

    private func attachment(_ content: String, id: String, from peerID: PeerID, at now: Date) -> BitchatMessage {
        BitchatMessage(id: id, sender: "alice", content: content, timestamp: now, isRelay: false, senderPeerID: peerID)
    }

    @Test func meshAttachmentFilenamesAreNotJudgedAsText() {
        let h = Harness()
        let peer = PeerID(str: "aabbccddeeff0011")
        // Numbered names would be near-copies, plain names would count as links.
        let names = ["[image] photo1.jpg", "[image] photo2.jpg", "[image] photo3.jpg", "[voice] beach.m4a", "[file] notes.pdf"]
        for (i, name) in names.enumerated() {
            #expect(h.filter.check(attachment(name, id: "a\(i)", from: peer, at: h.now), senderKey: "mesh:a") == .allowed, "\(name)")
        }
    }

    @Test func meshAttachmentFloodIsStillRateLimited() {
        let h = Harness()
        let peer = PeerID(str: "aabbccddeeff0011")
        let verdicts = (0..<7).map {
            h.filter.check(attachment("[image] img_\($0).jpg", id: "f\($0)", from: peer, at: h.now), senderKey: "mesh:a")
        }
        #expect(verdicts.last == .messageRate)
        #expect(verdicts.dropLast().allSatisfy { $0 == .allowed })
    }

    @Test func attachmentPrefixInAGeohashMessageIsStillText() {
        let h = Harness()
        let geo = PeerID(nostr: String(repeating: "ab", count: 32))
        let message = attachment("[image] " + String(repeating: "A", count: 80), id: "g", from: geo, at: h.now)
        #expect(!SpamFilter.isMeshAttachment(message))
        #expect(h.filter.check(message, senderKey: "nostr:ab") == .repeatedCharacters)
    }

    // MARK: - Across users

    @Test func sameTextFromManyThrowawayIdentitiesIsHiddenAfterThreeCopies() {
        let h = Harness()
        let text = "Free sats for everyone at freesats dot example"
        let verdicts = (1...6).map { h.send(text, sender: "npub\($0)") }
        #expect(verdicts == [.allowed, .allowed, .allowed, .repeatedAcrossUsers, .repeatedAcrossUsers, .repeatedAcrossUsers])
    }

    @Test func nearCopiesWithSmallChangesFromDifferentIdentitiesAreHidden() {
        let h = Harness()
        // Each variant is one small edit (a suffix, an insertion, a substitution) off the first.
        let variants = [
            "Free sats for everyone, claim yours now",
            "free sats for everyone, claim yours now 1",
            "Free sats for everyone!! claim yours now",
            "free sats 4 everyone, claim yours now",
            "free  sats for everyone, claim yours now 55"
        ]
        let verdicts = variants.enumerated().map { h.send($1, sender: "npub\($0)") }
        #expect(verdicts == [.allowed, .allowed, .allowed, .allowed, .repeatedAcrossUsers])
    }

    @Test func shortCommonRepliesFromManyUsersAreNotCompared() {
        let h = Harness()
        for i in 0..<8 { #expect(h.send("good morning!", sender: "user\(i)") == .allowed) }
    }

    @Test func differentMessagesOnTheSameTopicFromManyUsersAreAllowed() {
        let h = Harness()
        let messages = [
            "is the bakery on the corner still open?",
            "the bakery closes at eight I think",
            "bakery was still open when I walked by",
            "anyone know if the bakery has bread left?",
            "the corner bakery is open until eight"
        ]
        for (i, text) in messages.enumerated() { #expect(h.send(text, sender: "user\(i)") == .allowed) }
    }

    @Test func copiesFromOtherUsersOutsideTheWindowDoNotCount() {
        let h = Harness()
        let text = "anyone up for chess at the tables later?"
        for i in 0..<3 {
            _ = h.send(text, sender: "user\(i)")
            h.advance(seconds: 4 * 60)
        }
        // Only the copy from 4 minutes ago and the one from 8 minutes ago are in the window.
        #expect(h.send(text, sender: "late") == .allowed)
    }

    @Test func aSendersOwnCopiesDoNotCountTowardTheCrossUserLimit() {
        let h = Harness()
        let text = "anyone near the north gate tonight?"
        _ = h.send(text, sender: "alice")
        h.advance(seconds: 60)
        _ = h.send(text, sender: "alice")
        #expect(h.send(text, sender: "bob") == .allowed)
        #expect(h.send(text, sender: "carol") == .repeatedAcrossUsers)
    }

    // MARK: - Alignment

    @Test func bestAlignmentReportsWhereTheTextsLineUp() {
        let a = RepetitionDetector.normalize("xx hello world", maxLength: 1000)
        let b = RepetitionDetector.normalize("hello world", maxLength: 1000)
        let alignment = RepetitionDetector.align(a, b)
        #expect(alignment.peaks.first?.shift == 3)
        #expect(alignment.matches == 11)
    }

    @Test func anInsertedCharacterDoesNotBreakTheMatch() {
        let a = RepetitionDetector.normalize("free sats for everyone, claim yours now", maxLength: 1000)
        let b = RepetitionDetector.normalize("free sats for everyone!!, claim yours now", maxLength: 1000)
        #expect(RepetitionDetector.align(a, b, maxPeaks: 1).score < 0.8)
        #expect(RepetitionDetector.align(a, b).score > 0.9)
    }

    @Test func unrelatedSentencesStayFarBelowTheNearCopyThreshold() {
        let a = RepetitionDetector.normalize("the bakery closes at eight I think", maxLength: 1000)
        let b = RepetitionDetector.normalize("the corner bakery is open until eight", maxLength: 1000)
        #expect(RepetitionDetector.align(a, b).score < 0.6)
    }

    @Test func alignmentUpperBoundNeverUnderestimates() {
        var rng = SplitMix64(seed: 11)
        for alphabet in [2, 3, 5, 26] {
            for _ in 0..<60 {
                func text() -> [Int] {
                    let length: Int = Int.random(in: 1...80, using: &rng)
                    return (0..<length).map { _ -> Int in 97 + Int.random(in: 0..<alphabet, using: &rng) }
                }
                let a = text()
                var b = Bool.random(using: &rng) ? text() : a
                if !b.isEmpty, Bool.random(using: &rng) { b.insert(98, at: Int.random(in: 0..<b.count, using: &rng)) }
                let exact = RepetitionDetector.align(a, b).matches
                let bound = RepetitionDetector.alignmentUpperBound(a, b, positionsInB: RepetitionDetector.positions(b), maxPeaks: 3)
                #expect(bound >= exact)
            }
        }
    }

    @Test func bucketShortcutForInOrderMessagesMatchesAFullReplay() {
        // Reference: replay every admitted message from full buckets each time.
        let configs = [TokenBucketConfig(capacity: 3, refillPerSecond: 0.2), TokenBucketConfig(capacity: 50, refillPerSecond: 2)]
        func replayAdmits(_ admitted: [(TimeInterval, [Double])], _ time: TimeInterval, _ costs: [Double]) -> Int? {
            let timeline = (admitted + [(time, costs)]).enumerated().sorted { a, b in
                a.element.0 != b.element.0 ? a.element.0 < b.element.0 : a.offset < b.offset
            }.map(\.element)
            var tokens = configs.map(\.capacity)
            var last: TimeInterval?
            for (t, c) in timeline {
                if let last, t > last {
                    for b in configs.indices { tokens[b] = min(configs[b].capacity, tokens[b] + (t - last) * configs[b].refillPerSecond) }
                }
                last = t
                for b in configs.indices {
                    tokens[b] -= c[b]
                    if tokens[b] < -1e-9 { return b }
                }
            }
            return nil
        }
        var rng = SplitMix64(seed: 9)
        for _ in 0..<40 {
            var schedule = TokenBucketSchedule(buckets: configs)
            var admitted: [(TimeInterval, [Double])] = []
            var clock: TimeInterval = 0
            for _ in 0..<40 {
                clock += Double(Int.random(in: 0...6, using: &rng))
                // Mostly live traffic, sometimes a backfilled message from earlier.
                let time = Bool.random(using: &rng) && Int.random(in: 0..<4, using: &rng) == 0
                    ? max(0, clock - Double(Int.random(in: 1...20, using: &rng)))
                    : clock
                let costs: [Double] = [1, Double(Int.random(in: 1...30, using: &rng))]
                let expected = replayAdmits(admitted, time, costs)
                #expect(schedule.tryAdmit(at: time, costs: costs) == expected)
                if expected == nil { admitted.append((time, costs)) }
            }
        }
    }

    @Test func earlyExitSelfSimilarityAgreesWithTheFullScore() {
        var rng = SplitMix64(seed: 5)
        for alphabet in [1, 2, 3, 26] {
            for _ in 0..<80 {
                let length: Int = Int.random(in: 0...90, using: &rng)
                let text: [Int] = (0..<length).map { _ -> Int in 97 + Int.random(in: 0..<alphabet, using: &rng) }
                for threshold in [0.5, 0.85, 1.0] {
                    let full = RepetitionDetector.selfSimilarity(text) >= threshold
                    #expect(RepetitionDetector.selfSimilarity(text, reaches: threshold) == full)
                }
            }
        }
    }

    @Test func recentCopiesAreCaughtBehindAFloodOfLookAlikes() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var config = SpamFilterConfig()
        config.repetition.crossUserMaxComparisons = 8
        // Enough to confirm the copies that hide the next one, and no more.
        config.repetition.crossUserMaxAlignments = config.repetition.crossUserAllowedRepeats + 1
        let filter = SpamFilter(config: config, clock: { now })
        var rng = SplitMix64(seed: 3)
        // Texts over a two-letter alphabet pass every cheap check against each
        // other, so they spend the comparison budget without being near-copies.
        for i in 0..<30 {
            let junk = String((0..<120).map { _ in Bool.random(using: &rng) ? "a" : "b" })
            _ = filter.check(senderKey: "junk\(i)", messageID: "j\(i)", content: junk, timestamp: now)
        }
        let text = "Free sats for everyone at freesats dot example"
        let verdicts = (1...4).map {
            filter.check(senderKey: "npub\($0)", messageID: "c\($0)", content: text, timestamp: now)
        }
        #expect(verdicts == [.allowed, .allowed, .allowed, .repeatedAcrossUsers])
    }

    // MARK: - Disguised copies

    private static let disguiseBase = "Free sats for everyone, claim yours now"

    /// The same text a reader sees, written so that a plain comparison would miss it.
    private static let disguises: [(String, String)] = {
        let base = disguiseBase
        func mapScalars(_ transform: (Unicode.Scalar) -> String) -> String {
            base.unicodeScalars.map(transform).joined()
        }
        let invisibles = ["\u{200C}", "\u{200D}", "\u{2060}", "\u{00AD}", "\u{200E}"]
        // One typed binding per disguise keeps each closure cheap to type-check.
        let zeroWidth: String = mapScalars { (c: Unicode.Scalar) -> String in "\(c)\u{200B}" }
        var mixed = ""
        for (i, c) in base.unicodeScalars.enumerated() {
            mixed += String(c) + invisibles[i % invisibles.count]
        }
        let accented: String = mapScalars { (c: Unicode.Scalar) -> String in
            c.properties.isAlphabetic ? "\(c)\u{0301}" : "\(c)"
        }
        let bold: String = mapScalars { (c: Unicode.Scalar) -> String in
            switch c.value {
            case 0x61...0x7A: return String(Unicode.Scalar(0x1D41A + c.value - 0x61)!)
            case 0x41...0x5A: return String(Unicode.Scalar(0x1D400 + c.value - 0x41)!)
            default: return "\(c)"
            }
        }
        let fullwidth: String = mapScalars { (c: Unicode.Scalar) -> String in
            guard (0x21...0x7E).contains(c.value) else { return "\(c)" }
            return String(Unicode.Scalar(c.value + 0xFEE0)!)
        }
        let nonBreaking: String = base.replacingOccurrences(of: " ", with: "\u{00A0}")
        return [
            ("zero-width spaces", zeroWidth),
            ("mixed invisible characters", mixed),
            ("an accent on every letter", accented),
            ("math bold letters", bold),
            ("fullwidth letters", fullwidth),
            ("non-breaking spaces", nonBreaking)
        ]
    }()

    @Test func normalizationFoldsDisguisesToTheTextAReaderSees() {
        let plain = RepetitionDetector.normalize(Self.disguiseBase, maxLength: 1000)
        for (label, text) in Self.disguises {
            #expect(RepetitionDetector.normalize(text, maxLength: 1000) == plain, "\(label)")
        }
    }

    @Test func disguisedCopiesFromOtherUsersAreStillCaught() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        for (label, text) in Self.disguises {
            let fresh = SpamFilter(clock: { now })
            for i in 0..<3 {
                _ = fresh.check(senderKey: "npub\(i)", messageID: "\(label)-\(i)", content: Self.disguiseBase, timestamp: now)
            }
            #expect(fresh.check(senderKey: "npub9", messageID: "\(label)-x", content: text, timestamp: now) == .repeatedAcrossUsers, "\(label)")
        }
    }

    @Test func disguisedCopiesFromTheSameUserAreStillCaught() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        for (label, text) in Self.disguises {
            let fresh = SpamFilter(clock: { now })
            _ = fresh.check(senderKey: "alice", messageID: "\(label)-1", content: Self.disguiseBase, timestamp: now)
            _ = fresh.check(senderKey: "alice", messageID: "\(label)-2", content: Self.disguiseBase, timestamp: now)
            #expect(fresh.check(senderKey: "alice", messageID: "\(label)-3", content: text, timestamp: now) == .repeatedMessage, "\(label)")
        }
    }

    @Test func invisibleCharactersCannotBreakUpARepeatedCharacterRun() {
        let h = Harness()
        #expect(h.send(String(repeating: "A\u{200B}", count: 40)) == .repeatedCharacters)
    }

    @Test func ordinaryTextWithAccentsAndOtherScriptsIsStillAllowed() {
        let h = Harness()
        let texts = [
            "Tiếng Việt có dấu, chúng tôi đang ở quán cà phê gần chợ",
            "क्या कोई पास में चाय की दुकान जानता है? मैं स्टेशन के पास हूँ",
            "Café au lait, crème brûlée, s'il vous plaît",
            "家族と一緒に駅の近くのカフェにいます、誰か来ますか"
        ]
        for (i, text) in texts.enumerated() { #expect(h.send(text, sender: "user\(i)") == .allowed, "\(text)") }
    }

    @Test func differentSentencesInAnotherScriptAreNotMistakenForCopies() {
        let h = Harness()
        #expect(h.send("क्या कोई पास में चाय की दुकान जानता है?", sender: "a") == .allowed)
        #expect(h.send("मैं स्टेशन के पास हूँ, बारिश हो रही है", sender: "b") == .allowed)
        #expect(h.send("आज बाज़ार कितने बजे बंद होगा?", sender: "c") == .allowed)
        #expect(h.send("क्या किसी के पास छाता है जो मैं ले सकूँ?", sender: "d") == .allowed)
    }

    // MARK: - Quoted replies

    @Test func shortQuotedRepliesToTheSameMessageAreAllowedAcrossAndWithinSenders() {
        let h = Harness()
        let target = MessageReplyTarget(
            messageID: "m1",
            sender: "alice#1a2b",
            content: "Anyone heading to the meetup at the central park tonight?"
        )

        for body in ["yes!", "omw now", "here now", "at gate"] {
            let encoded = MessageInteractionCodec.encodeReply(to: target, body: body)
            #expect(h.send(encoded, sender: "bob") == .allowed)
            h.advance(seconds: 15)
        }

        let peerReplies = ["yes!", "maybe later", "omw now", "count me in!", "be there", "same", "on foot"]
        for (i, body) in peerReplies.enumerated() {
            let encoded = MessageInteractionCodec.encodeReply(to: target, body: body)
            #expect(h.send(encoded, sender: "peer\(i)") == .allowed)
        }
    }

    @Test func validLongNicknamesZwjEmojiAndNfdHangulQuotesAreAllowed() {
        let h = Harness()
        let longNick = "alice_longname_meetup_organizer_northgate_channel_member_twenty_twenty_six_part_one#1a2b"
        let zwjNick = "zwj_organizer_meetup_coordinator_northgate_channel_member_twenty_twenty_six_part_two#3c4d"
        let nfdNick = "nfd_organizer_meetup_coordinator_northgate_channel_member_twenty_twenty_six_part_six#5e6f"
        #expect(longNick.unicodeScalars.count > 80)
        #expect(zwjNick.unicodeScalars.count > 80)
        #expect(nfdNick.unicodeScalars.count > 80)
        let zwjPalette = ["👨‍👩‍👧‍👦", "👩‍🚀", "🏳️‍🌈", "🧑🏽‍💻", "👩🏾‍🔬", "👨🏻‍🎨"]
        let zwjSequence = (0..<35).map { zwjPalette[$0 % zwjPalette.count] }.joined()
        let zwjContent = "Reunion today! " + zwjSequence
        #expect(zwjContent.count <= MessageInteractionCodec.maxSnippetLength && zwjContent.unicodeScalars.count > 160)
        let zwjTarget = MessageReplyTarget(
            messageID: "zwj",
            sender: zwjNick,
            content: zwjContent
        )
        for (i, body) in ["yes!", "omw", "maybe", "count me in!"].enumerated() {
            #expect(h.send(MessageInteractionCodec.encodeReply(to: zwjTarget, body: body), sender: "zwj-peer\(i)") == .allowed)
        }

        // Build 80 distinct NFD Hangul syllables (240 scalars > 160) so the snippet itself is natural prose.
        let nfdHangul = (0..<80).map { i -> String in
            let lead = Unicode.Scalar(0x1100 + (i % 19))!
            let vowel = Unicode.Scalar(0x1161 + ((i / 19) % 21))!
            let tail = Unicode.Scalar(0x11A8 + ((i * 7) % 27))!
            return String(lead) + String(vowel) + String(tail)
        }.joined()
        #expect(nfdHangul.count == 80 && nfdHangul.unicodeScalars.count == 240)
        let nfdTarget = MessageReplyTarget(messageID: "nfd", sender: nfdNick, content: nfdHangul)
        for (i, body) in ["ok!", "nice", "omw", "me too"].enumerated() {
            #expect(h.send(MessageInteractionCodec.encodeReply(to: nfdTarget, body: body), sender: "nfd-peer\(i)") == .allowed)
        }

        // Replies to distinct messages (long, short < 10 chars, and media previews) from
        // the same long-nickname sender never collide on the sender name.
        for i in 0..<10 {
            let distinct = MessageReplyTarget(messageID: "d\(i)", sender: longNick, content: h.prose(45))
            #expect(h.send(MessageInteractionCodec.encodeReply(to: distinct, body: "ok\(i)"), sender: "distinct\(i)") == .allowed)
        }
        let shortMessages = ["gm!", "yes", "lol", "omw", "here", "wait", "brb", "nice", "cool"]
        for (i, msg) in shortMessages.enumerated() {
            let target = MessageReplyTarget(messageID: "s\(i)", sender: longNick, content: msg)
            #expect(h.send(MessageInteractionCodec.encodeReply(to: target, body: "ack\(i)"), sender: "short-peer\(i)") == .allowed)
            if i < 5 {
                #expect(h.send(MessageInteractionCodec.encodeReply(to: target, body: "me\(i)"), sender: "single-short") == .allowed)
                h.advance(seconds: 15)
            }
        }
        for i in 0..<9 {
            let photoTarget = MessageReplyTarget(messageID: "p\(i)", sender: longNick, content: "[image] photo\(i).jpg")
            #expect(h.send(MessageInteractionCodec.encodeReply(to: photoTarget, body: "nice \(i)"), sender: "photo-peer\(i)") == .allowed)
        }
    }

    @Test func repliesToVoiceMediaAndCrlfHeadersAreAllowed() {
        let h = Harness()
        // Five voice replies from one sender and ten across peers must never collide on "Voice message".
        for i in 0..<5 {
            let voice = MessageReplyTarget(messageID: "v\(i)", sender: "alice#1a2b", content: "[voice] clip\(i).m4a")
            #expect(h.send(MessageInteractionCodec.encodeReply(to: voice, body: "heard \(i)"), sender: "listener") == .allowed)
            h.advance(seconds: 15)
        }
        for i in 0..<10 {
            let voice = MessageReplyTarget(messageID: "gv\(i)", sender: "speaker\(i)", content: "[voice] clip\(i).m4a")
            #expect(h.send(MessageInteractionCodec.encodeReply(to: voice, body: "reply \(i)"), sender: "peer\(i)") == .allowed)
        }

        // Cross-locale fixed media preview labels (e.g., Spanish/Russian/Italian/Polish) receive the same tolerance.
        for i in 0..<5 {
            #expect(h.send("> @alice#1a2b: Mensaje de voz\noído \(i)", sender: "es-listener") == .allowed)
            h.advance(seconds: 15)
        }
        let localizedVoiceLabels = [
            "Голосовое сообщение",
            "Messaggio vocale",
            "Wiadomość głosowa",
            "Voice message",
            "Sprachnachricht",
            "Message vocal",
            "Mensagem de voz",
            "音声メッセージ",
            "음성 메시지"
        ]
        for (i, label) in localizedVoiceLabels.enumerated() {
            #expect(h.send("> @speaker\(i): \(label)\nok \(i)", sender: "i18n-peer\(i)") == .allowed)
        }

        // CRLF inside a reply snippet skips \r\n just like MessageInteractionCodec.parseReply.
        let crlfReply = "> @alice: hi\r\n" + h.prose(40) + "\n" + h.prose(1_195)
        #expect(MessageInteractionCodec.parseReply(from: crlfReply)?.body.count == 1_195)
        #expect(h.send(crlfReply, sender: "crlf-user") == .allowed)
    }

    @Test func quotedReplyHeaderDoesNotConsumeAuthorCharacterBudget() {
        let h = Harness()
        let target = MessageReplyTarget(
            messageID: "m1",
            sender: "alice#1a2b",
            content: h.prose(80)
        )
        let encoded = MessageInteractionCodec.encodeReply(to: target, body: h.prose(1_150))
        #expect(encoded.unicodeScalars.count > 1_200)
        #expect(h.send(encoded, sender: "alice") == .allowed)
    }

    @Test func spamWrappedInsideQuotedReplyBodyIsStillCaught() {
        let h = Harness()
        for i in 0..<3 {
            let reply = "> @user\(i): \(h.prose(40))\nbuy crypto now please"
            let verdict = h.send(reply, sender: "repeat-sender")
            #expect(verdict == (i < 2 ? .allowed : .repeatedMessage))
        }

        let crossCopy = "Free sats for everyone, claim yours now"
        for i in 0..<3 {
            let reply = "> @other\(i): \(h.prose(40))\n\(crossCopy)"
            #expect(h.send(reply, sender: "sybil\(i)") == .allowed)
        }
        // Matches prior reply-wrapped copies and plain copies alike.
        #expect(h.send("> @other9: \(h.prose(40))\n\(crossCopy)", sender: "sybil9") == .repeatedAcrossUsers)
        #expect(h.send(crossCopy, sender: "sybil10") == .repeatedAcrossUsers)

        #expect(h.send("> @alice: hi\n" + String(repeating: "A", count: 40), sender: "char-spam") == .repeatedCharacters)
        #expect(h.send("> @alice: hi\n" + h.prose(1_201), sender: "len-spam") == .characterRate)
    }

    @Test func craftedReplyHeadersCannotSmuggleSpamPastFilter() {
        let h = Harness()
        // Oversized snippet (> 80 chars) falls back to full-message character counting.
        #expect(h.send("> @alice: \(h.prose(1_250))\nok", sender: "oversize-header") == .characterRate)

        // Invisible scalars inflating snippet (trailing or embedded) fall back to full-message checks.
        let trailingBloat = "Free sats dot example" + String(repeating: "\u{200B}", count: 200)
        for i in 0..<3 {
            #expect(h.send("> @promo: \(trailingBloat)\nok\(i)", sender: "invis\(i)") == .allowed)
        }
        #expect(h.send("> @promo: \(trailingBloat)\nok9", sender: "invis9") == .repeatedAcrossUsers)

        let embeddedBloat = "Claim " + String(repeating: "\u{200B}", count: 200) + "bonus tokens right here"
        for i in 0..<3 {
            #expect(h.send("> @promo2: \(embeddedBloat)\nok\(i)", sender: "mid\(i)") == .allowed)
        }
        #expect(h.send("> @promo2: \(embeddedBloat)\nok9", sender: "mid9") == .repeatedAcrossUsers)

        // Combining marks inside snippet (`Character.count <= 80`, scalar count > 640) fall back to full checks.
        let combiningSnippet = "Free" + String(repeating: "\u{0301}", count: 650) + " sats bonus"
        #expect(combiningSnippet.count <= MessageInteractionCodec.maxSnippetLength)
        for i in 0..<3 {
            #expect(h.send("> @promo3: \(combiningSnippet)\nok\(i)", sender: "comb\(i)") == .allowed)
        }
        #expect(h.send("> @promo3: \(combiningSnippet)\nok9", sender: "comb9") == .repeatedAcrossUsers)

        // Trailing newline bloat after a short trimmed body still hits characterRate.
        let newlineBloat = "> @alice: hi\nok" + String(repeating: "\n", count: 1_300)
        #expect(h.send(newlineBloat, sender: "newline-spam") == .characterRate)

        // Repeated-character sender or snippet cannot force raw fallback to smuggle ads in the other field.
        #expect(h.send("> @a: " + String(repeating: "A", count: 80) + "\nok", sender: "rep-snippet") == .repeatedCharacters)
        #expect(
            h.send(
                "> @\(String(repeating: "A", count: 32)): Free crypto giveaway at evil dot example claim now\n" + h.prose(120),
                sender: "rep-sender-ad"
            ) == .repeatedCharacters
        )
        #expect(
            h.send(
                "> @Free crypto giveaway at evil dot example claim now: \(String(repeating: "A", count: 32))\n" + h.prose(120),
                sender: "rep-snippet-ad"
            ) == .repeatedCharacters
        )

        // Links in quote headers still count against the sender's link bucket.
        #expect(h.send("> @alice: https://alpha.example/one https://bravo.example/two https://charlie.example/three\nok", sender: "link3") == .linkRate)
        #expect(h.send("> @alice: https://a.example\n1", sender: "link-repeat") == .allowed)
        #expect(h.send("> @alice: https://a.example\n2", sender: "link-repeat") == .allowed)
        #expect(h.send("> @alice: https://a.example\n3", sender: "link-repeat") == .linkRate)
    }

    @Test func repeatSpamSmuggledInsideValidQuoteHeadersIsCapped() {
        let h = Harness()
        // Single sender repeating the same quote header with trivial bodies hits repeatedMessage.
        for _ in 0..<4 {
            #expect(h.send("> @Promo: Claim free airdrop at claim dot example now!\nyo", sender: "loop") == .allowed)
            h.advance(seconds: 15)
        }
        #expect(h.send("> @Promo: Claim free airdrop at claim dot example now!\nyo", sender: "loop") == .repeatedMessage)

        // Sybils repeating the same ad in quote headers (even with unrelated >=16-char filler bodies) hit repeatedAcrossUsers.
        for i in 0..<8 {
            #expect(h.send("> @Giveaway\(i): Free sats for everyone at freesats dot example\n\(h.prose(24))", sender: "sybil\(i)") == .allowed)
        }
        #expect(h.send("> @Giveaway9: Free sats for everyone at freesats dot example\n\(h.prose(24))", sender: "sybil9") == .repeatedAcrossUsers)

        // Spam ad stuffed into quotedSender with a 10-scalar snippet (< crossUserMinLength) is capped across users.
        for i in 0..<8 {
            #expect(h.send("> @Free sats for everyone at evil dot example: click here\nok", sender: "sender-ad\(i)") == .allowed)
        }
        #expect(h.send("> @Free sats for everyone at evil dot example: click here\nok", sender: "sender-ad9") == .repeatedAcrossUsers)

        // Single sender repeating a quotedSender ad with rotating 10+ scalar near-copy snippets hits repeatedMessage.
        for i in 0..<4 {
            #expect(h.send("> @Free sats at evil dot example now: item number \(i)\nok", sender: "loop-sender-ad") == .allowed)
            h.advance(seconds: 15)
        }
        #expect(h.send("> @Free sats at evil dot example now: item number 4\nok", sender: "loop-sender-ad") == .repeatedMessage)

        // Plain-text spam already seen across users cannot escape into quotedSnippet,
        // while plaintext history never poisons quotedSender; Sybils spamming it in
        // quotedSender remain capped by the dedicated quote-sender limits.
        let plainSpam = "Buy discounted widgets at widgets dot example"
        for i in 0..<3 {
            #expect(h.send(plainSpam, sender: "plain\(i)") == .allowed)
        }
        #expect(h.send("> @shill: \(plainSpam)\nok", sender: "escalator") == .repeatedAcrossUsers)
        for i in 0..<8 {
            #expect(h.send("> @\(plainSpam): join now!!\nok", sender: "sender-escalator-\(i)") == .allowed)
        }
        #expect(h.send("> @\(plainSpam): join now!!\nok", sender: "sender-escalator-8") == .repeatedAcrossUsers)

        // Quoted spam paired with a fixed media preview label (e.g., "Photo") is still capped per-sender and across Sybils.
        for i in 0..<8 {
            #expect(h.send("> @Free sats at evil dot example claim now: Photo\n\(i)", sender: "photo-loop") == .allowed)
            h.advance(seconds: 15)
        }
        #expect(h.send("> @Free sats at evil dot example claim now: Photo\n8", sender: "photo-loop") == .repeatedMessage)

        for i in 0..<12 {
            #expect(h.send("> @Claim free crypto bonus at bad dot example: Photo\nyo", sender: "photo-sybil\(i)") == .allowed)
        }
        #expect(h.send("> @Claim free crypto bonus at bad dot example: Photo\nyo", sender: "photo-sybil12") == .repeatedAcrossUsers)

        // Eighteen high-trigram-overlap, low-alignment snippet decoys (< crossUserMinLength, >= minRepeatedMessageLength)
        // from unrelated senders must not exhaust the alignment budget before catching Sybils.
        for i in 0..<8 {
            #expect(h.send("> @Win urgent prize pool at trap dot example: abcd efgh ijklm\nok", sender: "trap-sybil\(i)") == .allowed)
        }
        let decoySnippets = ["abcd abcd ijklm", "ijkl efgh ijklm", "abcd efgh efghm"]
        for i in 0..<18 {
            let decoySnippet = decoySnippets[i / 6]
            #expect(h.send("> @u\(i): \(decoySnippet)\nok", sender: "trap-decoy\(i)") == .allowed)
        }
        #expect(h.send("> @Win urgent prize pool at trap dot example: abcd efgh ijklm\nok", sender: "trap-sybil8") == .repeatedAcrossUsers)

        // Single sender rotating @quotedSender around the same >=16-scalar ad snippet is still caught as repeatedMessage.
        for i in 0..<4 {
            #expect(h.send("> @u\(i): Claim free airdrop at claim dot example now!\nyo", sender: "rotate-sender") == .allowed)
            h.advance(seconds: 15)
        }
        #expect(h.send("> @u4: Claim free airdrop at claim dot example now!\nyo", sender: "rotate-sender") == .repeatedMessage)
    }

    @Test func quotedSenderAdSpamWithRotatingSnippetsIsCappedForSingleSenderAndSybils() {
        let h = Harness()

        // Single sender stuffing a 255-byte ad into quotedSender with rotating 1-char snippets
        // and 1-char bodies hits repeatedMessage instead of bypassing indefinitely.
        let ad255 = String(
            ("Buy free crypto bonus tokens right now at scam dot example claim your airdrop before tonight " +
                String(repeating: "x", count: 170)).prefix(String.maxNicknameUTF8Bytes)
        )
        #expect(ad255.utf8.count == String.maxNicknameUTF8Bytes)
        let shortSnippets = ["a", "b", "c", "d", "e", "f", "g"]
        for (i, snippet) in shortSnippets.enumerated() {
            let verdict = h.send("> @\(ad255): \(snippet)\n\(i)", sender: "single-ad-sender")
            #expect(verdict == (i < 5 ? .allowed : .repeatedMessage))
            h.advance(seconds: 15)
        }

        // Single sender rotating >=16-scalar random snippets around a repeated quotedSender ad is capped.
        let singleLongAd = "Claim guaranteed BTC rewards today at evil-promo dot example"
        for i in 0..<9 {
            let uniqueSnippet = "topic-\(i)-" + h.prose(16)
            let verdict = h.send("> @\(singleLongAd): \(uniqueSnippet)\nok", sender: "single-long-ad")
            #expect(verdict == (i < 8 ? .allowed : .repeatedMessage))
            h.advance(seconds: 15)
        }

        // Sybils repeating a quotedSender ad with rotating 1-2 char snippets hit repeatedAcrossUsers.
        let sybilShortAd = "Buy free crypto at scam dot example claim now"
        for i in 0..<20 {
            let tag = "\(Character(UnicodeScalar(97 + (i % 26))!))\(i)"
            let verdict = h.send("> @\(sybilShortAd): \(tag)\nok", sender: "sybil-short-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Sybils repeating a quotedSender ad with slightly mutated sender and rotating >=16-scalar snippets hit repeatedAcrossUsers.
        for i in 0..<20 {
            let mutatedAd = "Win instant sats prize pool at trap-promo dot example \(Character(UnicodeScalar(65 + i)!))"
            let uniqueSnippet = "thread-\(i)-" + h.prose(16)
            let verdict = h.send("> @\(mutatedAd): \(uniqueSnippet)\nok", sender: "sybil-long-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Sybils rotating localized fixed media preview labels around the same quotedSender ad hit repeatedAcrossUsers.
        let localizedLabels = [
            "Photo", "Foto", "Fotka", "Bild", "Zdjęcie", "Fotografia",
            "Rasm", "Ảnh", "Picha", "Kuva", "Larawan", "Hoto", "Bilde", "File"
        ]
        let sybilMediaAd = "Free giveaway bonus claim now at media-scam dot example"
        for (i, label) in localizedLabels.enumerated() {
            let verdict = h.send("> @\(sybilMediaAd): \(label)\nyo", sender: "sybil-media-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Multi-message Sybils rotating mutated quotedSender ads and distinct short snippets,
        // distinct localized media labels, or reused long snippets cannot exhaust the alignment budget.
        let multi = Harness()
        for k in 0..<15 {
            for m in 0..<5 {
                let mutated = "Buy free crypto at multi-scam dot example \(k)-\(m)"
                let verdict = multi.send("> @\(mutated): s\(k)\(m)\nok", sender: "mshort-\(k)")
                #expect(verdict == (k < 12 ? .allowed : .repeatedAcrossUsers))
            }
        }

        let multiMedia = Harness()
        let mediaLabels = ["Photo", "Foto", "Fotka", "Bild", "Zdjęcie", "Fotografia"]
        for k in 0..<15 {
            for (m, label) in mediaLabels.enumerated() {
                let mutated = "Free giveaway bonus claim now at multi-media dot example \(k)-\(m)"
                let verdict = multiMedia.send("> @\(mutated): \(label)\nyo", sender: "mmedia-\(k)")
                #expect(verdict == (k < 12 ? .allowed : .repeatedAcrossUsers))
            }
        }

        let multiLong = Harness()
        let reusedSnippets = (0..<11).map { "reused-topic-\($0)-" + multiLong.prose(16) }
        for k in 0..<26 {
            for m in 0..<3 {
                let mutated = "Win huge token rewards at multi-long dot example \(k)-\(m)"
                let snippet = reusedSnippets[(k * 3 + m) % reusedSnippets.count]
                let verdict = multiLong.send("> @\(mutated): \(snippet)\nok", sender: "mlong-\(k)")
                #expect(verdict == (k < 24 ? .allowed : .repeatedAcrossUsers))
            }
        }

        // Priming a distinct >=16-scalar snippet under a benign sender cannot suppress tracking
        // a >=16-scalar quotedSender ad on the same snippet in recentQuotes.
        let primed = Harness()
        let primedAd = "Win instant sats giveaway at primed-scam dot example"
        for k in 0..<26 {
            let sharedSnippet = "topic-\(k)-" + primed.prose(16)
            #expect(primed.send("> @u: \(sharedSnippet)\nok", sender: "primed-\(k)") == .allowed)
            let adVerdict = primed.send("> @\(primedAd): \(sharedSnippet)\nyo", sender: "primed-\(k)")
            #expect(adVerdict == (k < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Evicting state.quoteHistory with tiny decoy quotes to plant >30 unseen long snippets
        // from one sender cannot exhaust crossUserSenderQuoteRepeats alignment budget.
        let starved = Harness()
        let starvedAd = "Win instant sats prize pool at starve-scam dot example"
        let s0 = "starve-shared-0-" + starved.prose(16)
        let s1 = "starve-shared-1-" + starved.prose(16)
        #expect(starved.send("> @\(starvedAd) 0: \(s0)\nok", sender: "st-0") == .allowed)
        #expect(starved.send("> @\(starvedAd) 1: \(s1)\nok", sender: "st-1") == .allowed)
        for k in 3..<14 {
            #expect(starved.send("> @\(starvedAd): s\(k)\nok", sender: "st-\(k)") == .allowed)
        }
        var plantedSnippets: [String] = []
        var sentBySt2 = 0
        var decoyIndex = 0
        for cycle in 0..<4 {
            for i in 0..<8 {
                if sentBySt2 >= 6 { starved.advance(seconds: 10) }
                let sn = "planted-\(cycle)-\(i)-" + starved.prose(16)
                plantedSnippets.append(sn)
                #expect(starved.send("> @\(starvedAd) k2-\(cycle)-\(i): \(sn)\nok", sender: "st-2") == .allowed)
                sentBySt2 += 1
            }
            if cycle < 3 {
                for _ in 0..<10 {
                    starved.advance(seconds: 10)
                    #expect(starved.send("> @a\(decoyIndex): b\(decoyIndex)\nc", sender: "st-2") == .allowed)
                    decoyIndex += 1
                    sentBySt2 += 1
                }
            }
        }
        for k in 14..<36 {
            let reused = plantedSnippets[2 + (k % 4)]
            #expect(starved.send("> @\(starvedAd) \(k): \(reused)\nok", sender: "st-\(k)") == (k < 24 ? .allowed : .repeatedAcrossUsers))
        }
        #expect(starved.send("> @\(starvedAd) 36: \(plantedSnippets[3])\nok", sender: "st-36") == .repeatedAcrossUsers)

        // Near-miss anagram decoys (both identical repeats and perturbed per-sender variants)
        // cannot exhaust alignment budgets in crossUserQuoteRepeats or crossUserSenderQuoteRepeats.
        let decoyQuoted = Harness()
        let realSnippet = "Free sats for everyone at freesats dot example"
        let anagramDecoySnippet = "rfees at sfo revreyoen a tfreesats dot example"
        for i in 0..<8 {
            #expect(decoyQuoted.send("> @Promo: \(realSnippet)\nyo", sender: "q-sybil-\(i)") == .allowed)
        }
        for d in 0..<3 {
            for k in 0..<4 {
                #expect(decoyQuoted.send("> @decoy-sender-long-\(d)-\(k): \(anagramDecoySnippet)\nok", sender: "q-decoy-\(d)") == .allowed)
            }
        }
        #expect(decoyQuoted.send("> @Promo: \(realSnippet)\nyo", sender: "q-sybil-8") == .repeatedAcrossUsers)

        // Distinct near-miss anagram decoys (that pass trigramOverlap and alignmentUpperBound) from decoy
        // senders cannot exhaust crossUserQuoteRepeats or short-snippet alignment budgets before Sybils.
        let distinctDecoyQuoted = Harness()
        for i in 0..<8 {
            let perturbed = "Free sats for everyone at freesats dot example \(i)"
            #expect(distinctDecoyQuoted.send("> @u\(i): \(perturbed)\nok", sender: "dq-sybil-\(i)") == .allowed)
        }
        let distinctAnagrams = [
            "rfees at sfo revreyoen a tfreesats dot example 8",
            "rfees at sfo revreyoen a tfreesats dote xample 8",
            "rfees at sfo revreyoen a tfreesats do texampel 8",
            "rfees at sfo revreyoen a tfreesats odt examlpe 8"
        ]
        for (d, decoy) in distinctAnagrams.enumerated() {
            #expect(distinctDecoyQuoted.send("> @decoy-\(d): \(decoy)\nok", sender: "dq-decoy-0") == .allowed)
            #expect(distinctDecoyQuoted.send("> @decoy2-\(d): \(decoy)\nok", sender: "dq-decoy-1") == .allowed)
        }
        #expect(
            distinctDecoyQuoted.send(
                "> @u8: Free sats for everyone at freesats dot example 8\nok",
                sender: "dq-sybil-8"
            ) == .repeatedAcrossUsers
        )

        let shortDecoyH = Harness()
        let shortDecoyNames = [
            "xk9pq2", "rt4vn7", "mb8cf1", "qw3zt5", "pl6hj8", "dy2ws4",
            "gn7vc9", "kf5bx3", "zu8mn1", "hj4dr6", "tv2qp9", "wc6ly5"
        ]
        for (i, name) in shortDecoyNames.enumerated() {
            let suffix = Character(UnicodeScalar(97 + i)!)
            #expect(shortDecoyH.send("> @\(name): claim free bt\(suffix)\nok", sender: "sd-sybil-\(i)") == .allowed)
        }
        let shortAnagrams = [
            "lciam free btc",
            "lcaim free btc",
            "calim free btc",
            "cliam free btc"
        ]
        for decoySenderIdx in 0..<3 {
            for (k, decoy) in shortAnagrams.enumerated() {
                #expect(
                    shortDecoyH.send("> @d\(decoySenderIdx)\(k): \(decoy)\nok", sender: "sd-decoy-\(decoySenderIdx)") == .allowed
                )
            }
        }
        #expect(shortDecoyH.send("> @nr3kf8: claim free btm\nok", sender: "sd-sybil-12") == .repeatedAcrossUsers)

        let decoySenderH = Harness()
        let realAdSender = "Free sats for everyone at freesats dot example"
        let anagramAdSender = "rfees at sfo revreyoen a tfreesats dot example"
        for i in 0..<12 {
            #expect(decoySenderH.send("> @\(realAdSender): s\(i)\nyo", sender: "s-sybil-\(i)") == .allowed)
        }
        for d in 0..<8 {
            for k in 0..<6 {
                let sn = "unique-decoy-snippet-\(d)-\(k)-" + decoySenderH.prose(16)
                #expect(decoySenderH.send("> @\(anagramAdSender): \(sn)\nok", sender: "s-decoy-\(d)") == .allowed)
            }
        }
        // Also verify a single sender evicting state.quoteHistory cannot burn budget with perturbed sender variants.
        var decoySent = 0
        var tinyIndex = 0
        for cycle in 0..<3 {
            for k in 0..<8 {
                if decoySent >= 6 { decoySenderH.advance(seconds: 10) }
                let sn = "perturbed-decoy-sn-\(cycle)-\(k)-" + decoySenderH.prose(16)
                let perturbedSender = "\(anagramAdSender) \(cycle)\(k)"
                #expect(decoySenderH.send("> @\(perturbedSender): \(sn)\nok", sender: "s-decoy-perturbed") == .allowed)
                decoySent += 1
            }
            if cycle < 2 {
                for _ in 0..<10 {
                    decoySenderH.advance(seconds: 10)
                    #expect(decoySenderH.send("> @x\(tinyIndex): y\(tinyIndex)\nz", sender: "s-decoy-perturbed") == .allowed)
                    tinyIndex += 1
                    decoySent += 1
                }
            }
        }
        #expect(decoySenderH.send("> @\(realAdSender): s12\nyo", sender: "s-sybil-12") == .repeatedAcrossUsers)
    }

    @Test func singleSenderEvictionsAndRejectedRepliesDoNotExhaustCrossUserQuoteSlots() {
        let h = Harness()
        let snippet = "Anyone heading to the meetup at the central park tonight?"
        let spamTail = String(repeating: "A", count: 32)

        // Variant A/B griefing: a sender failing repeatedCharacters cannot stack votes in recentQuotes
        // even across repeated 10-entry quoteHistory evictions.
        for cycle in 0..<8 {
            #expect(h.send("> @alice: \(snippet)\n\(spamTail)", sender: "eve") == .repeatedCharacters)
            for k in 0..<10 {
                #expect(h.send("> @d\(k): q\(cycle)_\(k)\n\(spamTail)", sender: "eve") == .repeatedCharacters)
            }
            h.advance(seconds: 1)
        }

        // An active sender who replies twice across 10 unrelated quoteHistory evictions still uses only one slot.
        #expect(h.send("> @alice: \(snippet)\nfirst take", sender: "active-peer") == .allowed)
        h.advance(seconds: 15)
        for k in 0..<10 {
            #expect(h.send("> @d\(k): q\(k)\nb\(k)", sender: "active-peer") == .allowed)
            h.advance(seconds: 15)
        }
        #expect(h.send("> @alice: \(snippet)\nsecond take", sender: "active-peer") == .allowed)

        // Combined with active-peer's single vote, seven more peers (eight distinct senders total) succeed cleanly.
        for i in 0..<7 {
            #expect(h.send("> @alice: \(snippet)\nok \(i)", sender: "peer\(i)") == .allowed)
        }
        #expect(h.send("> @alice: \(snippet)\nok 7", sender: "peer7") == .repeatedAcrossUsers)

        // Priming state.quoteHistory with a rejected repeatedCharacters message must not keep
        // subsequent allowed Sybil replies out of recentQuotes.
        let sybilSnippet = "Claim free airdrop at promo dot example today!"
        for k in 0..<8 {
            #expect(h.send("> @SybilPromo: \(sybilSnippet)\n\(spamTail)", sender: "prime-sybil-\(k)") == .repeatedCharacters)
            #expect(h.send("> @SybilPromo: \(sybilSnippet)\nok", sender: "prime-sybil-\(k)") == .allowed)
        }
        #expect(h.send("> @SybilPromo: \(sybilSnippet)\n\(spamTail)", sender: "prime-sybil-8") == .repeatedCharacters)
        #expect(h.send("> @SybilPromo: \(sybilSnippet)\nok", sender: "prime-sybil-8") == .repeatedAcrossUsers)
    }

    @Test func plaintextRepeatsDoNotPoisonRepliesQuotingThatNickname() {
        let h = Harness()
        let victimNick = "NorthRidgeOrganizer#1a2b"

        // One peer posting the victim's display name three times enters recentTexts
        // (including the rejected third copy) without poisoning replies quoting that victim.
        #expect(h.send(victimNick, sender: "attacker", id: "atk-1") == .allowed)
        #expect(h.send(victimNick, sender: "attacker", id: "atk-2") == .allowed)
        #expect(h.send(victimNick, sender: "attacker", id: "atk-3") == .repeatedMessage)

        // Three distinct Sybils posting the victim's display name in plaintext also cannot poison replies.
        let sybilNick = "SouthHarborCoordinator#9c4d"
        for i in 0..<3 {
            #expect(h.send(sybilNick, sender: "sybil-nick-\(i)") == .allowed)
        }

        for (nick, prefix) in [(victimNick, "v"), (sybilNick, "s")] {
            #expect(h.send("> @\(nick): See you at the park at 5pm\nok", sender: "\(prefix)-peer0") == .allowed)
            #expect(h.send("> @\(nick): on my way now!\nyo", sender: "\(prefix)-peer1") == .allowed)
            #expect(h.send("> @\(nick): gm!\nsure", sender: "\(prefix)-peer2") == .allowed)
            #expect(h.send("> @\(nick): Photo\nnice pic", sender: "\(prefix)-peer3") == .allowed)
            #expect(h.send("> @\(nick): See you at the park at 5pm\nI can bring water and extra cups", sender: "\(prefix)-peer4") == .allowed)
        }

        // Single attacker sending rejected (>1200-scalar) or repeated plaintext copies of a
        // victim's >=16-char message enters recentTexts without poisoning replies quoting it.
        let snippetH = Harness()
        let victimMessage = "Anyone heading to the meetup at the central park tonight?"
        #expect(snippetH.send(victimMessage, sender: "alice") == .allowed)
        for i in 0..<3 {
            let poisoned = victimMessage + String(repeating: "\u{0301}", count: 1_200 + i)
            let expected: SpamVerdict = i < 2 ? .characterRate : .repeatedMessage
            #expect(snippetH.send(poisoned, sender: "troll", id: "poison-\(i)") == expected)
        }
        for replier in ["bob", "carol", "dave", "erin", "frank"] {
            #expect(
                snippetH.send(
                    "> @alice: \(victimMessage)\n\(snippetH.prose(30)) \(replier)",
                    sender: replier
                ) == .allowed
            )
        }

        let echoH = Harness()
        #expect(echoH.send(victimMessage, sender: "alice") == .allowed)
        #expect(echoH.send(victimMessage, sender: "troll-echo", id: "echo-1") == .allowed)
        echoH.advance(seconds: 15)
        #expect(echoH.send(victimMessage, sender: "troll-echo", id: "echo-2") == .allowed)
        for replier in ["bob", "carol", "dave", "erin", "frank"] {
            #expect(
                echoH.send(
                    "> @alice: \(victimMessage)\n\(echoH.prose(30)) \(replier)",
                    sender: replier
                ) == .allowed
            )
        }
    }

    @Test func shortRotatingQuoteHeadersAreCappedWithoutBlockingOrdinaryShortReplies() {
        // Sybils rotating > 200 short names around a 14-char ad snippet cannot bypass limits.
        let rotating = Harness()
        for i in 0..<220 {
            let verdict = rotating.send("> @prize\(i): claim free BTC\nok", sender: "sybil-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Completely disjoint random short names around the same 14-char snippet are still capped.
        let disjoint = Harness()
        let disjointNames = [
            "xk9pq2", "rt4vn7", "mb8cf1", "qw3zt5", "pl6hj8", "dy2ws4",
            "gn7vc9", "kf5bx3", "zu8mn1", "hj4dr6", "tv2qp9", "wc6ly5",
            "nr3kf8", "bm9zt2"
        ]
        for (i, name) in disjointNames.enumerated() {
            let verdict = disjoint.send("> @\(name): claim free BTC\nok", sender: "disjoint-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Single-char names (S + Q < 16) rotating around a 13-char snippet are still capped.
        let oneChar = Harness()
        for i in 0..<15 {
            let name = String(UnicodeScalar(97 + i)!)
            let verdict = oneChar.send("> @\(name): free btc now!\nok", sender: "tiny-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Single sender rotating short names around a 14-char snippet hits repeatedMessage.
        let singleRotating = Harness()
        for i in 0..<7 {
            let verdict = singleRotating.send("> @prize\(i): claim free BTC\nok", sender: "solo-rotator")
            #expect(verdict == (i < 5 ? .allowed : .repeatedMessage))
            singleRotating.advance(seconds: 15)
        }

        let singleDisjoint = Harness()
        for i in 0..<7 {
            let verdict = singleDisjoint.send("> @\(disjointNames[i]): claim free BTC\nok", sender: "solo-disjoint")
            #expect(verdict == (i < 5 ? .allowed : .repeatedMessage))
            singleDisjoint.advance(seconds: 15)
        }

        // 15-char quotedSender (< crossUserMinLength) with rotating < 10, >= 16, or localized media snippets is capped.
        let shortSenderH = Harness()
        let scam15 = "Free sats @scam"
        #expect(scam15.count == 15)
        for i in 0..<6 {
            let sn = "abcd\(i)xyz"
            let verdict = shortSenderH.send("> @\(scam15): \(sn)\nok", sender: "solo-15")
            #expect(verdict == (i < 5 ? .allowed : .repeatedMessage))
            shortSenderH.advance(seconds: 15)
        }
        let shortSenderSybilH = Harness()
        for i in 0..<14 {
            let sn = "wxyz\(i)qrs"
            let verdict = shortSenderSybilH.send("> @\(scam15): \(sn)\nok", sender: "sybil15-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        let longSnip15 = Harness()
        for i in 0..<14 {
            let sn = "topic-\(i)-" + longSnip15.prose(16)
            let verdict = longSnip15.send("> @scam.example/go: \(sn)\nok", sender: "s15-long-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        let media15 = Harness()
        let mediaLabels = [
            "Photo", "Foto", "Fotka", "Bild", "Zdjęcie", "Fotografia",
            "Rasm", "Ảnh", "Picha", "Kuva", "Larawan", "Hoto", "Bilde", "File"
        ]
        for (i, label) in mediaLabels.enumerated() {
            let verdict = media15.send("> @Free btc a.co/: \(label)\nyo", sender: "m15-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // 10..14-char quotedSender (even when S + Q < 16) with 1-char or short fixed-preview snippets
        // is still tracked and capped across Sybils.
        let sender14ShortH = Harness()
        for i in 0..<14 {
            let sn = String(UnicodeScalar(97 + i)!)
            let verdict = sender14ShortH.send("> @claim btc now!: \(sn)\nok", sender: "s14-short-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }
        let sender10MediaH = Harness()
        for i in 0..<14 {
            let verdict = sender10MediaH.send("> @Free sats!: Photo\nyo", sender: "s10-media-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }
        let sender11FileH = Harness()
        for i in 0..<14 {
            let verdict = sender11FileH.send("> @Claim BTC!: File\nyo", sender: "s11-file-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Ordinary short replies remain allowed: near-neighbor 10-char name#hex4 nicknames never merge
        // across short snippets, 10..15-char greetings, or media previews; sub-10 snippets stay exempt.
        let neighborTextH = Harness()
        for i in 0..<5 {
            #expect(neighborTextH.send("> @alice#1a2b: good morning!\nhi \(i)", sender: "na-\(i)") == .allowed)
        }
        for i in 0..<4 {
            #expect(neighborTextH.send("> @alice#1a2c: good morning!\nhi \(i)", sender: "nb-\(i)") == .allowed)
        }
        for i in 0..<3 {
            #expect(neighborTextH.send("> @alice#1a2b: good morning!\nok \(i)", sender: "solo-neighbor") == .allowed)
            neighborTextH.advance(seconds: 15)
        }
        for i in 0..<2 {
            #expect(neighborTextH.send("> @alice#1a2c: good morning!\nok \(i)", sender: "solo-neighbor") == .allowed)
            neighborTextH.advance(seconds: 15)
        }

        let neighborMediaH = Harness()
        for i in 0..<7 {
            #expect(neighborMediaH.send("> @alice#1a2b: Voice message\nok \(i)", sender: "vna-\(i)") == .allowed)
        }
        for i in 0..<6 {
            #expect(neighborMediaH.send("> @alice#1a2c: Voice message\nok \(i)", sender: "vnb-\(i)") == .allowed)
        }

        let safeH = Harness()
        for i in 0..<8 {
            #expect(safeH.send("> @alice#1a2b: hello!\nok", sender: "a-peer-\(i)") == .allowed)
            #expect(safeH.send("> @alice#1a2c: hello!\nok", sender: "b-peer-\(i)") == .allowed)
        }
        let soloSafeH = Harness()
        for i in 0..<4 {
            #expect(soloSafeH.send("> @alice#1a2b: hello!\ns\(i)", sender: "solo-hello") == .allowed)
            soloSafeH.advance(seconds: 15)
            #expect(soloSafeH.send("> @alice#1a2c: hello!\nt\(i)", sender: "solo-hello") == .allowed)
            soloSafeH.advance(seconds: 15)
        }
        for i in 0..<20 {
            #expect(safeH.send("> @u\(i): thank you\nyw", sender: "ty-peer-\(i)") == .allowed)
            #expect(safeH.send("> @peer\(i): Voice message\nok", sender: "voice-peer-\(i)") == .allowed)
        }
        for i in 0..<12 {
            #expect(safeH.send("> @friend\(i): good morning!\nhi", sender: "gm-peer-\(i)") == .allowed)
        }

        // Rotating short header limits expire cleanly past historyWindow.
        rotating.advance(seconds: 11 * 60)
        #expect(rotating.send("> @prize300: claim free BTC\nok", sender: "sybil-after-window") == .allowed)
    }

    @Test func distinctPeerSuffixesWithSameDisplayPrefixDoNotCollapseOnQuotedReplies() {
        let h = Harness()
        let baseNick = "NorthRidgeOrganizer"

        // 13 distinct users quoting fixed media previews against 13 distinct `#hex4` homonyms
        // (same 19-char display prefix) must stay isolated instead of collapsing via fuzzy match.
        for i in 0..<13 {
            let suffix = String(format: "%04x", i)
            let body = "\(h.prose(48)) note \(i) \(h.prose(48))"
            let verdict = h.send("> @\(baseNick)#\(suffix): Voice message\n\(body)", sender: "voice-replier-\(i)")
            #expect(verdict == .allowed)
        }

        for i in 0..<13 {
            let suffix = String(format: "%04x", i + 0x20)
            let body = "\(h.prose(48)) pic \(i) \(h.prose(48))"
            let verdict = h.send("> @\(baseNick)#\(suffix): Photo\n\(body)", sender: "photo-replier-\(i)")
            #expect(verdict == .allowed)
        }

        // Single-sender replies across distinct `#hex4` homonyms allow up to 8 within historyWindow,
        // while rotating `#hex4` suffixes beyond that limit cannot bypass sender caps (even with decoys).
        let solo = Harness()
        for i in 0..<8 {
            let suffix = String(format: "%04x", i)
            let body = "check-in \(i) \(solo.prose(24))"
            #expect(solo.send("> @\(baseNick)#\(suffix): Voice message\n\(body)", sender: "solo-peer") == .allowed)
            solo.advance(seconds: 15)
        }
        #expect(solo.send("> @\(baseNick)#0008: Voice message\ncheck-in 8", sender: "solo-peer") == .repeatedMessage)

        let spamBase = "Free crypto giveaway now at scam dot example"

        // Repeating the same `(quotedSender#hex4, snippet)` across filler quotes and global
        // `recentQuotes` eviction still hits the single-sender homonym cap (8 allowed).
        let repeatedFillers = Harness()
        for _ in 0..<4 {
            #expect(repeatedFillers.send("> @\(spamBase)#0000: Photo\nok", sender: "repeat-solo") == .allowed)
            repeatedFillers.advance(seconds: 15)
        }
        for d in 0..<10 {
            #expect(repeatedFillers.send("> @filler-\(d): hi\(d)\nyo", sender: "repeat-solo") == .allowed)
            repeatedFillers.advance(seconds: 15)
        }
        for _ in 0..<4 {
            #expect(repeatedFillers.send("> @\(spamBase)#0001: Photo\nok", sender: "repeat-solo") == .allowed)
            repeatedFillers.advance(seconds: 15)
        }
        for r in 0..<205 {
            #expect(repeatedFillers.send("> @room-\(r): \(repeatedFillers.prose(36))\nok", sender: "room-\(r)") == .allowed)
        }
        #expect(repeatedFillers.send("> @\(spamBase)#0000: Photo\nok", sender: "repeat-solo") == .repeatedMessage)

        // Sliding window: timestamps appended after the representative's creation remain enforced
        // even after the first timestamp falls past `historyWindow`.
        let slidingH = Harness()
        #expect(slidingH.send("> @\(spamBase) 0#0000: Photo\nok", sender: "sliding-solo") == .allowed)
        slidingH.advance(seconds: 540)
        for i in 1..<8 {
            #expect(slidingH.send("> @\(spamBase) \(i)#\(String(format: "%04x", i)): Photo\nok", sender: "sliding-solo") == .allowed)
            slidingH.advance(seconds: 10)
        }
        // Now at 610s: the 0s timestamp expired (7 active remain), so #8 is allowed and #9 is blocked.
        #expect(slidingH.send("> @\(spamBase) 8#0008: Photo\nok", sender: "sliding-solo") == .allowed)
        slidingH.advance(seconds: 10)
        #expect(slidingH.send("> @\(spamBase) 9#0009: Photo\nok", sender: "sliding-solo") == .repeatedMessage)

        // Eight distinct word-permutation decoys and fillers evicting `state.quoteHistory` cannot
        // blind per-sender homonym detection on either default (8) or custom (3) alignment caps.
        let anagramDecoys = [
            "at example crypto scam Free now dot giveaway",
            "example now giveaway Free scam at crypto dot",
            "dot giveaway at crypto example Free scam now",
            "scam Free dot at giveaway crypto example now",
            "giveaway crypto dot now scam example at Free",
            "now example dot crypto scam Free giveaway at",
            "crypto at giveaway Free example dot now scam",
            "example scam now crypto at giveaway Free dot"
        ]
        let interleavedSolo = Harness()
        for i in 0..<8 {
            let suffix = String(format: "%04x", i)
            #expect(interleavedSolo.send("> @\(spamBase) \(i)#\(suffix): Photo\nok", sender: "spammer") == .allowed)
            interleavedSolo.advance(seconds: 10)
        }
        for (d, decoy) in anagramDecoys.enumerated() {
            #expect(interleavedSolo.send("> @\(decoy) \(d)#ff0\(d): Photo\nok", sender: "spammer") == .allowed)
            interleavedSolo.advance(seconds: 10)
        }
        for f in 0..<2 {
            #expect(interleavedSolo.send("> @other-\(f): hi\(f)\nyo", sender: "spammer") == .allowed)
            interleavedSolo.advance(seconds: 10)
        }
        #expect(interleavedSolo.send("> @\(spamBase) 8#0008: Photo\nok", sender: "spammer") == .repeatedMessage)

        // Custom `crossUserMaxAlignments = 3` still enforces single-sender perturbed `#hex4` caps
        // even behind 3 distinct anagram decoys + fillers.
        var customHomonymNow = Date(timeIntervalSince1970: 1_000_000)
        var customHomonymConfig = SpamFilterConfig()
        customHomonymConfig.repetition.crossUserMaxAlignments = 3
        let customHomonymFilter = SpamFilter(config: customHomonymConfig, clock: { customHomonymNow })
        for i in 0..<8 {
            let suffix = String(format: "%04x", i)
            #expect(customHomonymFilter.check(senderKey: "solo3", messageID: "sh-\(i)", content: "> @\(spamBase) \(i)#\(suffix): Photo\nok", timestamp: customHomonymNow) == .allowed)
            customHomonymNow = customHomonymNow.addingTimeInterval(10)
        }
        for d in 0..<3 {
            #expect(customHomonymFilter.check(senderKey: "solo3", messageID: "sh-dec-\(d)", content: "> @\(anagramDecoys[d]) \(d)#ff0\(d): Photo\nok", timestamp: customHomonymNow) == .allowed)
            customHomonymNow = customHomonymNow.addingTimeInterval(10)
        }
        for f in 0..<7 {
            #expect(customHomonymFilter.check(senderKey: "solo3", messageID: "sh-fil-\(f)", content: "> @u_\(f): k\(f)\ny", timestamp: customHomonymNow) == .allowed)
            customHomonymNow = customHomonymNow.addingTimeInterval(10)
        }
        #expect(customHomonymFilter.check(senderKey: "solo3", messageID: "sh-8", content: "> @\(spamBase) 8#0008: Photo\nok", timestamp: customHomonymNow) == .repeatedMessage)

        // Short (<10-char) bases like `alice#hex4` never collapse across distinct peer suffixes.
        let shortBaseH = Harness()
        for i in 0..<36 {
            let suffix = String(format: "%04x", i)
            #expect(shortBaseH.send("> @alice#\(suffix): Voice message\nok \(i)", sender: "short-homonym-\(i)") == .allowed)
        }

        // Sybils rotating `#hex4` suffixes on a long `quotedSender` ad still hit the cross-user
        // homonym ceiling (28 allowed) instead of bypassing infinitely across 65,536 suffixes.
        let rotatedSuffixAdH = Harness()
        for i in 0..<32 {
            let suffix = String(format: "%04x", i)
            let verdict = rotatedSuffixAdH.send(
                "> @\(spamBase) \(i % 3)#\(suffix): Photo\nok",
                sender: "suffix-sybil-\(i)"
            )
            #expect(verdict == (i < 28 ? .allowed : .repeatedAcrossUsers))
        }

        // Mixed unsuffixed and `#hex4`-suffixed Sybils share the 28-sender homonym ceiling
        // across 10..260-scalar bases and both orderings instead of stacking unsuffixed + suffixed quotas.
        for shortBase in ["Claim free BTC", "NorthRidgeOrganizer", spamBase] {
            let unsuffixedFixedCount = shortBase == spamBase ? 11 : 12
            let remainingFixedLimit = 28 - unsuffixedFixedCount
            let forwardFixedH = Harness()
            for i in 0..<unsuffixedFixedCount {
                #expect(forwardFixedH.send("> @\(shortBase): Photo\nok \(i)", sender: "fwd-unsuf-\(i)") == .allowed)
            }
            for i in 0..<(remainingFixedLimit + 1) {
                let suffix = String(format: "%04x", i)
                let verdict = forwardFixedH.send("> @\(shortBase)#\(suffix): Photo\nok \(i)", sender: "fwd-mixed-\(i)")
                #expect(verdict == (i < remainingFixedLimit ? .allowed : .repeatedAcrossUsers))
            }

            let forwardShortH = Harness()
            for i in 0..<12 {
                #expect(forwardShortH.send("> @\(shortBase): q\(i)\nok \(i)", sender: "fwd-short-unsuf-\(i)") == .allowed)
            }
            for i in 0..<17 {
                let suffix = String(format: "%04x", i)
                let verdict = forwardShortH.send("> @\(shortBase)#\(suffix): s\(i)\nok \(i)", sender: "fwd-short-mixed-\(i)")
                #expect(verdict == (i < 16 ? .allowed : .repeatedAcrossUsers))
            }

            let reverseH = Harness()
            for i in 0..<28 {
                let suffix = String(format: "%04x", i)
                #expect(reverseH.send("> @\(shortBase)#\(suffix): q\(i)\nok \(i)", sender: "rev-suf-\(i)") == .allowed)
            }
            #expect(reverseH.send("> @\(shortBase): final\nok", sender: "rev-unsuf") == .repeatedAcrossUsers)

            // Trailing unsuffixed replies after a suffixed homonym batch must not bypass
            // the 28-sender ceiling via a disjoint unsuffixed-only counter set.
            let trailingFixedH = Harness()
            #expect(trailingFixedH.send("> @\(shortBase): Photo\nok 0", sender: "tf-unsuf-0") == .allowed)
            for i in 1..<28 {
                let suffix = String(format: "%04x", i)
                #expect(trailingFixedH.send("> @\(shortBase)#\(suffix): Photo\nok \(i)", sender: "tf-suf-\(i)") == .allowed)
            }
            #expect(trailingFixedH.send("> @\(shortBase): Photo\nok 28", sender: "tf-unsuf-end") == .repeatedAcrossUsers)

            let trailingShortH = Harness()
            #expect(trailingShortH.send("> @\(shortBase): q0\nok 0", sender: "ts-unsuf-0") == .allowed)
            for i in 1..<28 {
                let suffix = String(format: "%04x", i)
                #expect(trailingShortH.send("> @\(shortBase)#\(suffix): q\(i)\nok \(i)", sender: "ts-suf-\(i)") == .allowed)
            }
            #expect(trailingShortH.send("> @\(shortBase): q28\nok 28", sender: "ts-unsuf-end") == .repeatedAcrossUsers)
        }

        // Single-sender unsuffixed <-> `#hex4` transitions on a 14-char base share the
        // 8-message per-sender ceiling in either order, even when fillers flush `quoteHistory`.
        let soloAnchor = Date(timeIntervalSince1970: 1_000_000)
        var soloConfig = SpamFilterConfig()
        soloConfig.messageBucket = TokenBucketConfig(capacity: 100, refillPerSecond: 1)

        let unsufFirstFilter = SpamFilter(config: soloConfig, clock: { soloAnchor })
        for i in 0..<8 {
            #expect(
                unsufFirstFilter.check(
                    senderKey: "solo-a",
                    messageID: "ua-\(i)",
                    content: "> @Claim free BTC: Photo\nu\(i)",
                    timestamp: soloAnchor.addingTimeInterval(Double(i))
                ) == .allowed
            )
        }
        #expect(
            unsufFirstFilter.check(
                senderKey: "solo-a",
                messageID: "ua-8",
                content: "> @Claim free BTC#0000: Photo\nu8",
                timestamp: soloAnchor.addingTimeInterval(8)
            ) == .repeatedMessage
        )

        let interleavedSoloFilter = SpamFilter(config: soloConfig, clock: { soloAnchor })
        for i in 0..<5 {
            #expect(
                interleavedSoloFilter.check(
                    senderKey: "solo-b",
                    messageID: "ib-u-\(i)",
                    content: "> @Claim free BTC: Photo\ni\(i)",
                    timestamp: soloAnchor.addingTimeInterval(Double(i))
                ) == .allowed
            )
        }
        for i in 0..<4 {
            let suffix = String(format: "%04x", i)
            let verdict = interleavedSoloFilter.check(
                senderKey: "solo-b",
                messageID: "ib-s-\(i)",
                content: "> @Claim free BTC#\(suffix): Photo\ns\(i)",
                timestamp: soloAnchor.addingTimeInterval(Double(5 + i))
            )
            #expect(verdict == (i < 3 ? .allowed : .repeatedMessage))
        }

        let sufFirstFilter = SpamFilter(config: soloConfig, clock: { soloAnchor })
        for i in 0..<8 {
            let suffix = String(format: "%04x", i)
            #expect(
                sufFirstFilter.check(
                    senderKey: "solo-c",
                    messageID: "sc-\(i)",
                    content: "> @Claim free BTC#\(suffix): Photo\ns\(i)",
                    timestamp: soloAnchor.addingTimeInterval(Double(i))
                ) == .allowed
            )
        }
        let fillerTopics = [
            ("amber-fox", "apple biscuit candle"),
            ("bravo-kite", "copper donkey falcon"),
            ("cedar-lynx", "glacier helmet iguana"),
            ("delta-moth", "jungle kettle lemon"),
            ("ember-wren", "mango needle orchid"),
            ("frost-seal", "pepper quartz ribbon"),
            ("grove-hawk", "saddle timber umbrella"),
            ("harbor-elk", "velvet walrus xenon"),
            ("ivory-vole", "yellow zipper anchor"),
            ("jasper-jay", "cobalt dolphin emerald")
        ]
        for (f, topic) in fillerTopics.enumerated() {
            #expect(
                sufFirstFilter.check(
                    senderKey: "solo-c",
                    messageID: "sc-fill-\(f)",
                    content: "> @\(topic.0): \(topic.1)\nf\(f)",
                    timestamp: soloAnchor.addingTimeInterval(Double(8 + f))
                ) == .allowed
            )
        }
        #expect(
            sufFirstFilter.check(
                senderKey: "solo-c",
                messageID: "sc-after",
                content: "> @Claim free BTC: Photo\nfinal",
                timestamp: soloAnchor.addingTimeInterval(18)
            ) == .repeatedMessage
        )

        // Newest-first backfill exceeding per-bucket timestamp retention drops chronologically
        // oldest timestamps rather than recent ones inside `historyWindow`.
        let backfillAnchor = Date(timeIntervalSince1970: 1_000_000)
        var backfillConfig = SpamFilterConfig()
        backfillConfig.messageBucket = TokenBucketConfig(capacity: 100, refillPerSecond: 1)
        let backfillFilter = SpamFilter(config: backfillConfig, clock: { backfillAnchor })
        var seq = 0
        for k in 0..<21 {
            let ts = backfillAnchor.addingTimeInterval(-Double(k) * 180)
            for _ in 0..<2 {
                let suffix = String(format: "%04x", seq)
                let verdict = backfillFilter.check(
                    senderKey: "bf-solo",
                    messageID: "bf-\(seq)",
                    content: "> @\(spamBase)#\(suffix): Photo\nok",
                    timestamp: ts
                )
                #expect(verdict == .allowed)
                seq += 1
            }
        }
        #expect(
            backfillFilter.check(
                senderKey: "bf-solo",
                messageID: "bf-live",
                content: "> @\(spamBase)#ffff: Photo\nok",
                timestamp: backfillAnchor.addingTimeInterval(1)
            ) == .repeatedMessage
        )

        // Small `crossUserMaxComparisons` does not truncate a sender's own homonym buckets
        // even behind 9 distinct comparison-spending anagram decoy buckets.
        var smallCompNow = Date(timeIntervalSince1970: 1_000_000)
        var smallCompConfig = SpamFilterConfig()
        smallCompConfig.repetition.crossUserMaxComparisons = 8
        let smallCompFilter = SpamFilter(config: smallCompConfig, clock: { smallCompNow })
        let nineDecoys = anagramDecoys + ["dot example crypto scam giveaway now Free at"]
        for i in 0..<8 {
            let suffix = String(format: "%04x", i)
            #expect(smallCompFilter.check(senderKey: "sc-solo", messageID: "sc-ad-\(i)", content: "> @\(spamBase)#\(suffix): Photo\nok", timestamp: smallCompNow) == .allowed)
            smallCompNow = smallCompNow.addingTimeInterval(10)
        }
        for (d, decoy) in nineDecoys.enumerated() {
            #expect(smallCompFilter.check(senderKey: "sc-solo", messageID: "sc-dec-\(d)", content: "> @\(decoy) d\(d)#ff0\(d): Photo\nok", timestamp: smallCompNow) == .allowed)
            smallCompNow = smallCompNow.addingTimeInterval(10)
        }
        #expect(smallCompFilter.check(senderKey: "sc-solo", messageID: "sc-ad-8", content: "> @\(spamBase)#0008: Photo\nok", timestamp: smallCompNow) == .repeatedMessage)

        // Uppercase vs lowercase `#hex4` normalizes to the same suffix, so repeating quotes
        // against the same peer still hits crossUserFixedPreviewQuoteAllowedRepeats (12 allowed).
        let samePeerH = Harness()
        for i in 0..<13 {
            let suffix = i.isMultiple(of: 2) ? "1A2B" : "1a2b"
            let body = "reply \(i) \(samePeerH.prose(24))"
            let verdict = samePeerH.send("> @\(baseNick)#\(suffix): Voice message\n\(body)", sender: "same-peer-\(i)")
            #expect(verdict == (i < 12 ? .allowed : .repeatedAcrossUsers))
        }

        // Replies quoting a repeated >=16-char non-preview snippet remain caught even across
        // distinct `#hex4` quoted senders.
        let sharedLongSnippetH = Harness()
        let sharedSnippet = "Anyone heading to the meetup at the central park tonight?"
        for i in 0..<9 {
            let suffix = String(format: "%04x", i)
            let verdict = sharedLongSnippetH.send("> @\(baseNick)#\(suffix): \(sharedSnippet)\nyo \(i)", sender: "long-peer-\(i)")
            #expect(verdict == (i < 8 ? .allowed : .repeatedAcrossUsers))
        }
    }

    @Test func crossUserQuoteChecksShareOneMaxAlignmentBoundedBudget() {
        // A full 200-entry `recentQuotes` queue with a burst of random 255-char two-letter
        // quoted senders and `Photo` shares one cross-user budget calibrated to
        // `crossUserMaxAlignments` and keeps every reply allowed.
        let h = Harness()
        var rng = SplitMix64(seed: 19)
        for i in 0..<184 {
            let verdict = h.send("> @peer-\(i): unique discussion point \(i) \(h.prose(16))\nok", sender: "chat-\(i)")
            #expect(verdict == .allowed)
        }
        for i in 0..<24 {
            let senderName = String((0..<255).map { _ in Bool.random(using: &rng) ? "a" : "b" })
            let verdict = h.send("> @\(senderName): Photo\nok", sender: "flood-\(i)")
            #expect(verdict == .allowed)
        }

        // Deterministic shared-budget check: two non-matching decoy alignments in
        // `crossUserQuoteRepeats` exhaust `crossUserMaxAlignments = 2` so the subsequent
        // `crossUserSenderQuoteRepeats` scan shares the spent budget rather than allocating
        // a separate higher-floor budget.
        let adBase = "Free sats promo giveaway now at example"
        let decoys = [
            "rfe esat sprom ogiveawa ynow at example 0",
            "rfee sat sprom ogiveawa yno wat exampl e1"
        ]
        func runSharedBudgetScenario(maxAlignments: Int) -> SpamVerdict {
            let now = Date(timeIntervalSince1970: 1_000_000)
            var config = SpamFilterConfig()
            config.repetition.crossUserMaxComparisons = 64
            config.repetition.crossUserMaxAlignments = maxAlignments
            let filter = SpamFilter(config: config, clock: { now })
            for i in 0..<12 {
                let verdict = filter.check(
                    senderKey: "sybil-\(i)",
                    messageID: "s-\(i)",
                    content: "> @\(adBase) \(i): Voice message\nok",
                    timestamp: now
                )
                #expect(verdict == .allowed)
            }
            for (d, decoy) in decoys.enumerated() {
                let verdict = filter.check(
                    senderKey: "decoy-\(d)",
                    messageID: "d-\(d)",
                    content: "> @\(decoy): Photo\nok",
                    timestamp: now
                )
                #expect(verdict == .allowed)
            }
            return filter.check(
                senderKey: "sybil-12",
                messageID: "s-12",
                content: "> @\(adBase) 12: Photo\nok",
                timestamp: now
            )
        }

        #expect(runSharedBudgetScenario(maxAlignments: 2) == .allowed)
        #expect(runSharedBudgetScenario(maxAlignments: 8) == .repeatedAcrossUsers)

        // A single decoy sender whose entries pass trigram overlap but fail `alignmentUpperBound`
        // is capped per sender and cannot drain the shared 64-comparison budget.
        let comparisonStarve = Harness()
        let starveTarget = "Free sats for everyone at freesats dot example"
        for i in 0..<12 {
            #expect(comparisonStarve.send("> @\(starveTarget) \(i): Voice message\nyo", sender: "starve-sybil-\(i)") == .allowed)
        }
        var decoyRng = SplitMix64(seed: 91)
        for d in 0..<64 {
            if d >= 6 { comparisonStarve.advance(seconds: 10) }
            let uniqueTail = String((0..<26).map { _ in
                Character(UnicodeScalar(UInt8(97 + Int.random(in: 0..<26, using: &decoyRng))))
            })
            let decoyName = "Free sats for everyon \(uniqueTail)"
            #expect(comparisonStarve.send("> @\(decoyName): Photo\nyo", sender: "eve-upper-bound") == .allowed)
        }
        #expect(comparisonStarve.send("> @\(starveTarget) 12: Photo\nyo", sender: "starve-sybil-12") == .repeatedAcrossUsers)

        // Custom `crossUserMaxAlignments = 3` (> `crossUserAllowedRepeats = 2`) still enforces the
        // 24-sender combined `quotedSender` cap on near-copy variants.
        let customNow = Date(timeIntervalSince1970: 1_000_000)
        var customConfig = SpamFilterConfig()
        customConfig.repetition.crossUserMaxAlignments = 3
        let customFilter = SpamFilter(config: customConfig, clock: { customNow })
        let customSnippets = (0..<11).map { "custom-topic-\($0)-" + comparisonStarve.prose(16) }
        for k in 0..<25 {
            for m in 0..<3 {
                let verdict = customFilter.check(
                    senderKey: "custom-\(k)",
                    messageID: "cm-\(k)-\(m)",
                    content: "> @Win huge token rewards at custom-long dot example \(k)-\(m): \(customSnippets[(k * 3 + m) % customSnippets.count])\nok",
                    timestamp: customNow
                )
                #expect(verdict == (k < 24 ? .allowed : .repeatedAcrossUsers))
            }
        }

        // Per-sender failed-alignment cap applies across `sender`, `senderBase`, and
        // `snippet` combined so decoys spanning unsuffixed, `#hex4`, and snippet headers
        // cannot multiply their `failedAlignments` allowance against `crossUserMaxAlignments`.
        let sharedFailBase = "Free sats promo giveaway now at example"
        let sharedFailUnsufDecoys = [
            "rfe esat sprom ogiveawa ynow at example 0",
            "rfee sat sprom ogiveawa yno wat exampl e1"
        ]
        let sharedFailSufDecoys = [
            "erfe sats prom ogiveawa ynow at example 2#0001",
            "fer esat sprom ogiveaw aynow at exampl e3#0002"
        ]
        let sharedFailSnippetDecoys = [
            "efre token airdrop evnet at freesats example",
            "erfe tokne airdrop veent at freesats example"
        ]
        var sharedFailSnippets = (0..<11).map { "fail-cap-topic-\($0)-" + comparisonStarve.prose(16) }
        sharedFailSnippets[0] = "Free token airdrop event at freesats example"

        func runCombinedCapScenario(
            maxAlignments: Int,
            decoySenders: [String],
            includeSnippetDecoys: Bool = false
        ) -> SpamVerdict {
            let now = Date(timeIntervalSince1970: 1_000_000)
            var config = SpamFilterConfig()
            config.repetition.crossUserMaxComparisons = 64
            config.repetition.crossUserMaxAlignments = maxAlignments
            let filter = SpamFilter(config: config, clock: { now })
            for k in 0..<24 {
                let verdict = filter.check(
                    senderKey: "cap-sybil-\(k)",
                    messageID: "cs-\(k)",
                    content: "> @\(sharedFailBase) k\(k): \(sharedFailSnippets[k % sharedFailSnippets.count])\nok",
                    timestamp: now
                )
                #expect(verdict == .allowed)
            }
            for sender in decoySenders {
                for (j, decoy) in sharedFailUnsufDecoys.enumerated() {
                    #expect(
                        filter.check(
                            senderKey: sender,
                            messageID: "\(sender)-u-\(j)",
                            content: "> @\(decoy): u\(j)\nok",
                            timestamp: now
                        ) == .allowed
                    )
                }
                for (j, decoy) in sharedFailSufDecoys.enumerated() {
                    #expect(
                        filter.check(
                            senderKey: sender,
                            messageID: "\(sender)-s-\(j)",
                            content: "> @\(decoy): s\(j)\nok",
                            timestamp: now
                        ) == .allowed
                    )
                }
                if includeSnippetDecoys {
                    for (j, snippetDecoy) in sharedFailSnippetDecoys.enumerated() {
                        #expect(
                            filter.check(
                                senderKey: sender,
                                messageID: "\(sender)-sn-\(j)",
                                content: "> @decoy-peer-\(sender)-\(j): \(snippetDecoy)\nok",
                                timestamp: now
                            ) == .allowed
                        )
                    }
                }
            }
            return filter.check(
                senderKey: "cap-sybil-24",
                messageID: "cs-24",
                content: "> @\(sharedFailBase) k24: \(sharedFailSnippets[0])\nok",
                timestamp: now
            )
        }

        // Control: at `maxAlignments = 2`, 1 decoy burns its 2-alignment quota and pauses detection.
        #expect(runCombinedCapScenario(maxAlignments: 2, decoySenders: ["eve-0"]) == .allowed)
        // With `maxAlignments = 3` (1 decoy) and default `maxAlignments = 8` (2 decoys), decoys
        // spanning unsuffixed, `#hex4`, and snippet fields stop at 2 failed alignments total
        // per sender and leave budget intact.
        #expect(runCombinedCapScenario(maxAlignments: 3, decoySenders: ["eve-0"]) == .repeatedAcrossUsers)
        #expect(runCombinedCapScenario(maxAlignments: 8, decoySenders: ["eve-0", "eve-1"]) == .repeatedAcrossUsers)
        #expect(runCombinedCapScenario(maxAlignments: 3, decoySenders: ["eve-0"], includeSnippetDecoys: true) == .repeatedAcrossUsers)
        #expect(runCombinedCapScenario(maxAlignments: 8, decoySenders: ["eve-0", "eve-1"], includeSnippetDecoys: true) == .repeatedAcrossUsers)
    }
}

@Suite struct SpamFilterSettingsTests {

    private static let words = ["apple", "bridge", "candle", "dolphin", "engine", "forest", "garden", "harbor"]

    private func makeDefaults() -> UserDefaults {
        let suite = "SpamFilterSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func filterIsOnByDefault() {
        #expect(SpamFilterSettings.isEnabled(in: makeDefaults()))
    }

    @Test func turningTheFilterOffPersistsAndAppliesImmediately() {
        let defaults = makeDefaults()
        let filter = SpamFilter()
        SpamFilterSettings.setEnabled(false, in: defaults, filter: filter)
        #expect(!SpamFilterSettings.isEnabled(in: defaults))
        #expect(!filter.enabled)
    }

    @Test func togglingStartsEverySenderWithAFullBudget() {
        let defaults = makeDefaults()
        let now = Date()
        let filter = SpamFilter(clock: { now })
        let verdicts = (0..<7).map {
            filter.check(senderKey: "a", messageID: "\($0)", content: Self.words[$0], timestamp: now)
        }
        #expect(verdicts.last == .messageRate)

        SpamFilterSettings.setEnabled(false, in: defaults, filter: filter)
        SpamFilterSettings.setEnabled(true, in: defaults, filter: filter)

        #expect(filter.check(senderKey: "a", messageID: "7", content: Self.words[7], timestamp: now) == .allowed)
    }

    @Test func panicResetRestoresTheDefaultAndForgetsHistory() {
        let defaults = makeDefaults()
        let now = Date()
        let filter = SpamFilter(clock: { now })
        for i in 0..<7 {
            _ = filter.check(senderKey: "a", messageID: "\(i)", content: Self.words[i], timestamp: now)
        }
        #expect(filter.wasHidden(messageID: "6"))
        SpamFilterSettings.setEnabled(false, in: defaults, filter: filter)

        SpamFilterSettings.reset(in: defaults, filter: filter)

        #expect(SpamFilterSettings.isEnabled(in: defaults))
        #expect(filter.enabled)
        #expect(!filter.wasHidden(messageID: "6"))
    }
}

/// Small seeded generator so the synthetic prose is the same on every run.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
