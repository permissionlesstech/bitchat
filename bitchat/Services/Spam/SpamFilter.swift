//
// SpamFilter.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

enum SpamVerdict: Equatable {
    case allowed
    case messageRate
    case characterRate
    case linkRate
    case repeatedMessage
    case repeatedAcrossUsers
    case repeatedCharacters

    var isSpam: Bool { self != .allowed }
}

/// Decides whether an incoming public message should be hidden.
///
/// Each sender gets three token buckets (messages, characters, links; see
/// `SpamFilterConfig`) plus three repetition checks: a message that repeats
/// itself internally, a near-copy of the sender's own recent history, and a
/// near-copy of what *other* senders posted recently. The last one catches spam
/// spread over many throwaway identities, which per-sender limits cannot see.
/// Hidden messages never spend tokens, but they do enter the repetition history
/// so a spammer cannot cycle the same text.
///
/// Verdicts are remembered by message ID, so the same message arriving over
/// several links or relays is judged once and counted once.
///
/// Mirrors bitchat-android's `spam` package, with the same defaults.
final class SpamFilter: @unchecked Sendable {

    /// Process-wide filter shared by the mesh and geohash intake, starting
    /// from the user's saved choice.
    static let shared: SpamFilter = {
        let filter = SpamFilter()
        filter.enabled = SpamFilterSettings.isEnabled(in: .standard)
        return filter
    }()

    /// A message prepared for comparison: its leading characters and their trigrams.
    private struct QuoteTarget {
        let time: TimeInterval
        let senderText: [Int]
        let senderFingerprint: Fingerprint?
        let senderBaseText: [Int]
        let senderBaseFingerprint: Fingerprint?
        let hasPeerSuffix: Bool
        let snippetText: [Int]
        let snippetFingerprint: Fingerprint?
        let isFixedPreviewLabel: Bool
    }

    struct BoundedReplyParts {
        let parsed: ParsedReplyContent
        let rawTail: Substring
    }

    private struct ReplyParts {
        let body: String
        let rawTail: Substring
        let target: QuoteTarget
    }

    private struct QuoteEntry {
        let senderKey: String
        let target: QuoteTarget
    }

    static let maxReplyQuotedSenderUTF8Bytes = String.maxNicknameUTF8Bytes + 5
    private static let maxReplyQuotedSnippetScalars = MessageInteractionCodec.maxSnippetLength * 8
    private static let maxReplyHeaderScalars =
        3 + maxReplyQuotedSenderUTF8Bytes + 2 + maxReplyQuotedSnippetScalars + 2
    /// Up to four replies by one sender (and eight across senders) to the same
    /// quoted message within `historyWindow` stay allowed, capping quote-header spam.
    private static let allowedQuoteRepeatsPerSender = 3
    private static let crossUserQuoteAllowedRepeats = 7
    /// Media/Cashu preview labels collide across distinct attachments from one peer,
    /// so they keep a higher per-(sender, label) allowance while capping label spam.
    private static let allowedFixedPreviewQuoteRepeatsPerSender = 7
    private static let crossUserFixedPreviewQuoteAllowedRepeats = 11
    /// Bounds rotating-snippet ad spam stuffed into `quotedSender` (>= `minRepeatedMessageLength`)
    /// while preserving legitimate multi-message replies to long-nickname peers.
    private static let allowedShortSnippetSenderQuoteRepeatsPerSender = 4
    private static let allowedSenderQuoteRepeatsPerSender = 7
    private static let crossUserSenderQuoteAllowedRepeats = 11
    private static let crossUserShortSnippetQuoteAllowedRepeats = 11
    private static let crossUserLongSnippetDistinctTargetsAllowed = 11
    private static let crossUserCombinedSenderQuoteAllowedRepeats = 23
    private static let crossUserHomonymQuoteAllowedRepeats = 27
    private static let maxFailedQuoteAlignmentsPerSender = 2
    private static let maxFailedQuoteComparisonsPerSender = 4
    private static let maxQuoteAlignmentsPerMaxAlignment = 16
    private static let maxPerSenderHomonymBuckets = 24
    private static let defaultMaxAnalyzedLength = RepetitionConfig().maxAnalyzedLength
    private static let defaultNormalizedPreviewLabels: Set<[Int]> = Set(
        MessageInteractionCodec.fixedPreviewLabels.map {
            RepetitionDetector.normalize($0, maxLength: defaultMaxAnalyzedLength)
        }
    )

    private struct Fingerprint {
        let time: TimeInterval
        let text: [Int]
        let trigrams: [Int]
    }

    private struct SharedEntry {
        let senderKey: String
        let fingerprint: Fingerprint
        let isAccepted: Bool
    }

    private struct HomonymBaseBucket {
        let representative: QuoteTarget
        var timestamps: [TimeInterval]
    }

    private struct SenderState {
        var rate: TokenBucketSchedule
        var history: [Fingerprint] = []
        var quoteHistory: [QuoteTarget] = []
        var homonymQuoteBuckets: [HomonymBaseBucket] = []
        var lastActive: UInt64
    }

    /// Bounded arrival-order ring and inverted trigram index for cross-user near-copy checks.
    private struct RecentTextIndex {
        private var entries: [SharedEntry] = []
        private var startSequence = 0
        private var trigrams: [Int: [Int]] = [:]

        mutating func removeAll() {
            entries.removeAll()
            startSequence = 0
            trigrams.removeAll()
        }

        mutating func append(_ entry: SharedEntry, limit: Int) {
            let sequence = startSequence + entries.count
            entries.append(entry)
            for trigram in entry.fingerprint.trigrams { trigrams[trigram, default: []].append(sequence) }
            while entries.count > limit {
                let oldest = entries.removeFirst()
                // The oldest text holds the smallest sequence number in each of its lists.
                for trigram in oldest.fingerprint.trigrams {
                    guard var sequences = trigrams[trigram] else { continue }
                    sequences.removeFirst()
                    trigrams[trigram] = sequences.isEmpty ? nil : sequences
                }
                startSequence += 1
            }
        }

        /// Scans newest first so the comparison budget falls on the oldest texts
        /// if a burst of look-alikes ever exhausts it.
        func repeatsOtherSenders(
            _ senderKey: String,
            length: Int,
            message: Fingerprint,
            minLength: Int,
            allowedRepeats: Int,
            config: RepetitionConfig,
            acceptedDistinctSendersOnly: Bool = false
        ) -> Bool {
            guard length >= minLength else { return false }
            var copies = 0
            var matchedSenders = Set<String>()
            var budget = ComparisonBudget(
                comparisons: config.crossUserMaxComparisons,
                alignments: config.crossUserMaxAlignments
            )
            // Shared distinct trigrams per recent text (by position), from the
            // index: the same counts `trigramOverlap` would find, without visiting
            // unrelated texts.
            var shared = [Int](repeating: 0, count: entries.count)
            shared.withUnsafeMutableBufferPointer { shared in
                for trigram in message.trigrams {
                    guard let sequences = trigrams[trigram] else { continue }
                    for sequence in sequences { shared[sequence - startSequence] += 1 }
                }
            }
            // Newest first. A zero threshold admits texts that share nothing.
            for index in shared.indices.reversed() where shared[index] > 0 || config.minSharedTrigrams <= 0 {
                let entry = entries[index]
                guard entry.senderKey != senderKey else { continue }
                if acceptedDistinctSendersOnly {
                    guard entry.isAccepted, !matchedSenders.contains(entry.senderKey) else { continue }
                }
                guard !budget.isSpent else { break }
                let larger = max(entry.fingerprint.trigrams.count, message.trigrams.count)
                let overlap = larger == 0 ? 1 : Double(shared[index]) / Double(larger)
                guard SpamFilter.isNearCopy(entry.fingerprint, message, sharedTrigrams: overlap, config: config, budget: &budget) else { continue }
                if acceptedDistinctSendersOnly {
                    matchedSenders.insert(entry.senderKey)
                }
                copies += 1
                if copies > allowedRepeats { return true }
            }
            return false
        }
    }

    private let lock = NSLock()
    private let clock: () -> Date
    private var _enabled = true
    private var _config: SpamFilterConfig
    private var senders: [String: SenderState] = [:]
    private var activity: UInt64 = 0
    /// Recent texts from every sender, for the cross-user repeat check.
    private var recentTexts = RecentTextIndex()
    /// Recent quote headers from every sender, capping Sybil quote-ad floods.
    private var recentQuotes: [QuoteEntry] = []
    private var verdicts: [String: SpamVerdict] = [:]
    private var verdictOrder: [String] = []
    private var verdictHead = 0

    init(config: SpamFilterConfig = SpamFilterConfig(), clock: @escaping () -> Date = Date.init) {
        self._config = config
        self.clock = clock
    }

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }

    /// Changing the limits forgets every sender, so new budgets start full.
    var config: SpamFilterConfig {
        get { lock.withLock { _config } }
        set {
            lock.withLock {
                _config = newValue
                clearLocked()
            }
        }
    }

    /// Returns true when the message must be kept out of the chat.
    /// `senderKey` must identify the author stably within a transport.
    func shouldHide(_ message: BitchatMessage, senderKey: String) -> Bool {
        check(message, senderKey: senderKey).isSpam
    }

    func check(_ message: BitchatMessage, senderKey: String) -> SpamVerdict {
        check(
            senderKey: senderKey,
            messageID: message.id,
            content: message.content,
            timestamp: message.timestamp,
            isText: !Self.isMeshAttachment(message)
        )
    }

    /// A received image, voice note or file, which the timeline shows as
    /// `[image] <filename>`. Its filename is not text someone wrote, so only
    /// the message rate applies. Like the timeline's media detection, only
    /// mesh senders can attach files: the same line in a geohash or bridged
    /// message stays text, so the prefix can't dodge the text checks there.
    static func isMeshAttachment(_ message: BitchatMessage) -> Bool {
        if let peerID = message.senderPeerID, peerID.isGeoChat || peerID.isGeoDM || peerID.isBridge {
            return false
        }
        let categories: [MimeType.Category] = [.image, .audio, .file]
        return categories.contains { category in
            guard message.content.hasPrefix(category.messagePrefix) else { return false }
            let filename = String(message.content.dropFirst(category.messagePrefix.count))
            return BitchatMessage.isSafeMediaFilename(filename)
        }
    }

    func check(
        senderKey: String,
        messageID: String,
        content: String,
        timestamp: Date,
        isText: Bool = true
    ) -> SpamVerdict {
        lock.lock()
        defer { lock.unlock() }
        guard _enabled else { return .allowed }
        if let verdict = verdicts[messageID] { return verdict }

        let config = _config
        let now = clock().timeIntervalSince1970
        let oldestTrusted = now - config.maxBackdate
        let time = min(max(timestamp.timeIntervalSince1970, oldestTrusted), now)
        // Taken out while it changes, so its arrays aren't copied on write.
        var state = senders.removeValue(forKey: senderKey) ?? SenderState(
            rate: TokenBucketSchedule(buckets: [config.messageBucket, config.characterBucket, config.linkBucket]),
            lastActive: 0
        )
        activity += 1
        state.lastActive = activity
        state.rate.prune(before: oldestTrusted)

        let repetition = config.repetition
        let replyParts = isText ? Self.eligibleReplyParts(from: content, time: time, config: repetition) : nil
        let characterSource = replyParts?.rawTail ?? content[...]
        let text = isText
            ? RepetitionDetector.normalize(replyParts?.body ?? content, maxLength: repetition.maxAnalyzedLength)
            : nil
        var fingerprint: Fingerprint?
        if let text { fingerprint = Self.makeFingerprint(text, time: time, config: repetition) }

        let verdict: SpamVerdict
        var homonymBucketIndex: Int?
        if let text, let fingerprint {
            let hasHeaderRepeatedChars = replyParts.map {
                Self.hasRepeatedCharacters($0.target.senderText, config: repetition) ||
                    Self.hasRepeatedCharacters($0.target.snippetText, config: repetition)
            } ?? false
            if Self.hasRepeatedCharacters(text, config: repetition) || hasHeaderRepeatedChars {
                verdict = .repeatedCharacters
            } else if Self.repeatsHistory(state.history, length: text.count, message: fingerprint, allowedRepeats: repetition.allowedRepeats, config: repetition) {
                verdict = .repeatedMessage
            } else if recentTexts.repeatsOtherSenders(senderKey, length: text.count, message: fingerprint, minLength: repetition.crossUserMinLength, allowedRepeats: repetition.crossUserAllowedRepeats, config: repetition) {
                verdict = .repeatedAcrossUsers
            } else if let replyParts, let quoteVerdict = quoteRepeatVerdict(
                replyParts,
                senderKey: senderKey,
                state: state,
                config: repetition,
                matchedHomonymBucketIndex: &homonymBucketIndex
            ) {
                verdict = quoteVerdict
            } else {
                verdict = admitRate(&state, content: content, characterSource: characterSource, time: time, isText: isText)
            }
            state.history.append(fingerprint)
            if state.history.count > repetition.historySize {
                state.history.removeFirst(state.history.count - repetition.historySize)
            }
            if text.count >= repetition.crossUserMinLength {
                recentTexts.append(
                    SharedEntry(senderKey: senderKey, fingerprint: fingerprint, isAccepted: verdict == .allowed),
                    limit: repetition.crossUserHistorySize
                )
            }
            if let replyParts {
                state.quoteHistory.append(replyParts.target)
                if state.quoteHistory.count > repetition.historySize {
                    state.quoteHistory.removeFirst(state.quoteHistory.count - repetition.historySize)
                }
                if verdict == .allowed {
                    if replyParts.target.hasPeerSuffix,
                       replyParts.target.senderBaseText.count >= repetition.minRepeatedMessageLength {
                        Self.appendHomonymQuote(
                            replyParts.target,
                            at: homonymBucketIndex,
                            into: &state.homonymQuoteBuckets,
                            config: repetition
                        )
                    }
                    // Count each sender once in `recentQuotes` using active entries rather
                    // than `state.quoteHistory`, so prior rejected replies (such as
                    // `repeatedCharacters`) cannot keep an allowed copy out of `recentQuotes`.
                    if Self.shouldTrackCrossUserQuoteTarget(replyParts.target, config: repetition),
                       !hasTrackedCrossUserQuote(senderKey: senderKey, matching: replyParts.target, config: repetition) {
                        recentQuotes.append(QuoteEntry(senderKey: senderKey, target: replyParts.target))
                        if recentQuotes.count > repetition.crossUserHistorySize {
                            recentQuotes.removeFirst(recentQuotes.count - repetition.crossUserHistorySize)
                        }
                    }
                }
            }
        } else {
            verdict = admitRate(&state, content: content, characterSource: characterSource, time: time, isText: isText)
        }

        senders[senderKey] = state
        evictSendersIfNeeded(limit: config.maxTrackedSenders)
        remember(verdict, for: messageID, limit: config.maxRememberedVerdicts)
        return verdict
    }

    /// Whether a message already checked was hidden, without judging or
    /// counting it again. Lets mention notifications and haptics, which run
    /// after intake, skip what intake dropped.
    func wasHidden(messageID: String) -> Bool {
        lock.withLock { _enabled && verdicts[messageID]?.isSpam == true }
    }

    /// Forgets all senders, e.g. when the filter is toggled or the app is wiped.
    func reset() {
        lock.withLock { clearLocked() }
    }

    /// Key for geohash messages, by the sender's per-geohash Nostr pubkey.
    /// Matches the public intake's sender key, so both geohash paths share
    /// one budget per sender.
    static func nostrSenderKey(pubkeyHex: String) -> String {
        "nostr:" + pubkeyHex.lowercased()
    }

    // MARK: - Checks

    private func clearLocked() {
        senders.removeAll()
        recentTexts.removeAll()
        recentQuotes.removeAll()
        verdicts.removeAll()
        verdictOrder.removeAll()
        verdictHead = 0
        activity = 0
    }

    /// Parses a `> @sender: snippet\nbody` reply envelope only when its header
    /// fits within the UTF-8, scalar, and invisible-padding bounds shared by
    /// `SpamFilter` and downstream intake normalizers.
    static func parseBoundedReply(_ content: String) -> BoundedReplyParts? {
        guard content.hasPrefix("> @") else { return nil }
        let utf8 = content.utf8
        let scanLimit = utf8.index(
            utf8.startIndex,
            offsetBy: maxReplyHeaderScalars * 4,
            limitedBy: utf8.endIndex
        ) ?? utf8.endIndex
        guard let newlineIndex = firstBareNewlineIndex(in: content, upTo: scanLimit) else {
            return nil
        }
        let rawHeader = content[..<newlineIndex]
        guard rawHeader.unicodeScalars.count <= maxReplyHeaderScalars,
              let parsed = MessageInteractionCodec.parseReply(from: content) else {
            return nil
        }
        guard parsed.quotedSender.utf8.count <= maxReplyQuotedSenderUTF8Bytes,
              parsed.quotedSnippet.count <= MessageInteractionCodec.maxSnippetLength,
              parsed.quotedSnippet.unicodeScalars.count <= maxReplyQuotedSnippetScalars else {
            return nil
        }
        // Reject invisible or whitespace padding trimmed away by `parseReply` (on Apple
        // platforms `CharacterSet.whitespaces` strips U+200B as well as spaces).
        let expectedHeaderScalars = 3 + parsed.quotedSender.unicodeScalars.count + 2 + parsed.quotedSnippet.unicodeScalars.count
        guard rawHeader.unicodeScalars.count <= expectedHeaderScalars + 2 else {
            return nil
        }
        return BoundedReplyParts(
            parsed: parsed,
            rawTail: content[content.index(after: newlineIndex)...]
        )
    }

    /// Extracts the author-written body of a `> @sender: snippet\nbody` reply
    /// so quoting someone else's text does not trip repetition or character
    /// limits, while checking header bounds and repetition so a crafted prefix
    /// cannot smuggle spam.
    private static func eligibleReplyParts(
        from content: String,
        time: TimeInterval,
        config: RepetitionConfig
    ) -> ReplyParts? {
        guard let bounded = parseBoundedReply(content) else { return nil }
        let parsed = bounded.parsed
        let normalizedSender = RepetitionDetector.normalize(
            parsed.quotedSender,
            maxLength: config.maxAnalyzedLength
        )
        let normalizedSnippet = RepetitionDetector.normalize(
            parsed.quotedSnippet,
            maxLength: config.maxAnalyzedLength
        )
        guard !normalizedSender.isEmpty,
              !normalizedSnippet.isEmpty else {
            return nil
        }
        let isFixedPreviewLabel = config.maxAnalyzedLength == defaultMaxAnalyzedLength
            ? defaultNormalizedPreviewLabels.contains(normalizedSnippet)
            : MessageInteractionCodec.fixedPreviewLabels.contains {
                RepetitionDetector.normalize($0, maxLength: config.maxAnalyzedLength) == normalizedSnippet
            }
        let hasPeerSuffix = trailingHex4Suffix(in: normalizedSender) != nil
        let senderBaseText = hasPeerSuffix ? Array(normalizedSender.dropLast(5)) : normalizedSender
        let senderFingerprint = normalizedSender.count >= config.minRepeatedMessageLength
            ? makeFingerprint(normalizedSender, time: time, config: config)
            : nil
        let senderBaseFingerprint: Fingerprint?
        if hasPeerSuffix {
            senderBaseFingerprint = senderBaseText.count >= config.minRepeatedMessageLength
                ? makeFingerprint(senderBaseText, time: time, config: config)
                : nil
        } else {
            senderBaseFingerprint = senderFingerprint
        }
        let snippetFingerprint = normalizedSnippet.count >= config.minRepeatedMessageLength
            ? makeFingerprint(normalizedSnippet, time: time, config: config)
            : nil
        let target = QuoteTarget(
            time: time,
            senderText: normalizedSender,
            senderFingerprint: senderFingerprint,
            senderBaseText: senderBaseText,
            senderBaseFingerprint: senderBaseFingerprint,
            hasPeerSuffix: hasPeerSuffix,
            snippetText: normalizedSnippet,
            snippetFingerprint: snippetFingerprint,
            isFixedPreviewLabel: isFixedPreviewLabel
        )
        return ReplyParts(
            body: parsed.body,
            rawTail: bounded.rawTail,
            target: target
        )
    }

    /// Matches `String.firstIndex(of: "\n")` within `limit`: a UTF-8 `0x0A`
    /// preceded by `0x0D` is part of `\r\n` (one Swift `Character`) and skipped.
    private static func firstBareNewlineIndex(
        in content: String,
        upTo limit: String.UTF8View.Index
    ) -> String.Index? {
        let utf8 = content.utf8
        var idx = utf8.startIndex
        while idx < limit {
            if utf8[idx] == 0x0A {
                let isCRLF = idx > utf8.startIndex && utf8[utf8.index(before: idx)] == 0x0D
                if !isCRLF, let position = idx.samePosition(in: content) {
                    return position
                }
            }
            idx = utf8.index(after: idx)
        }
        return nil
    }

    private static func shouldTrackCrossUserQuoteTarget(_ target: QuoteTarget, config: RepetitionConfig) -> Bool {
        if target.senderText.count + target.snippetText.count >= config.crossUserMinLength ||
            target.senderText.count >= config.minRepeatedMessageLength {
            return true
        }
        return !target.isFixedPreviewLabel && target.snippetText.count >= config.minRepeatedMessageLength
    }

    private static func crossUserQuoteBudget(config: RepetitionConfig) -> ComparisonBudget {
        let scaledAlignments = config.crossUserMaxAlignments.multipliedReportingOverflow(
            by: maxQuoteAlignmentsPerMaxAlignment
        )
        let alignmentCap = min(
            config.crossUserMaxComparisons,
            scaledAlignments.overflow ? .max : scaledAlignments.partialValue
        )
        return ComparisonBudget(
            comparisons: config.crossUserMaxComparisons,
            alignments: alignmentCap,
            failedAlignments: config.crossUserMaxAlignments
        )
    }

    private func quoteRepeatVerdict(
        _ replyParts: ReplyParts,
        senderKey: String,
        state: SenderState,
        config: RepetitionConfig,
        matchedHomonymBucketIndex: inout Int?
    ) -> SpamVerdict? {
        let target = replyParts.target
        if !target.isFixedPreviewLabel,
           let snippetFP = target.snippetFingerprint,
           target.snippetText.count >= config.crossUserMinLength,
           recentTexts.repeatsOtherSenders(
               senderKey,
               length: target.snippetText.count,
               message: snippetFP,
               minLength: config.crossUserMinLength,
               allowedRepeats: config.crossUserAllowedRepeats,
               config: config,
               acceptedDistinctSendersOnly: true
           ) {
            return .repeatedAcrossUsers
        }
        let senderLimit = target.isFixedPreviewLabel
            ? Self.allowedFixedPreviewQuoteRepeatsPerSender
            : Self.allowedQuoteRepeatsPerSender
        if Self.quoteCopies(
            in: state.quoteHistory,
            matching: target,
            config: config
        ) > senderLimit {
            return .repeatedMessage
        }
        let trackCrossUser = Self.shouldTrackCrossUserQuoteTarget(target, config: config)
        var crossUserBudget = trackCrossUser
            ? Self.crossUserQuoteBudget(config: config)
            : ComparisonBudget(comparisons: 0, alignments: 0, failedAlignments: 0)
        var crossUserMemo = QuoteMatchMemo()
        if trackCrossUser,
           crossUserQuoteRepeats(
               senderKey: senderKey,
               matching: target,
               config: config,
               budget: &crossUserBudget,
               memo: &crossUserMemo
           ) {
            return .repeatedAcrossUsers
        }
        if target.senderText.count >= config.minRepeatedMessageLength {
            let senderHistoryResult = Self.senderQuoteRepeatsPerSenderExceeded(
                target,
                in: state.quoteHistory,
                config: config
            )
            if senderHistoryResult.exceeded {
                return .repeatedMessage
            }
            let homonymResult = Self.inspectHomonymQuoteBuckets(
                target,
                in: state.homonymQuoteBuckets,
                unsuffixedBaseMatches: senderHistoryResult.unsuffixedBaseMatches,
                config: config
            )
            matchedHomonymBucketIndex = homonymResult.matchedBucketIndex
            if homonymResult.exceeded {
                return .repeatedMessage
            }
            if trackCrossUser,
               crossUserSenderQuoteRepeats(
                   senderKey: senderKey,
                   matching: target,
                   config: config,
                   budget: &crossUserBudget,
                   memo: &crossUserMemo
               ) {
                return .repeatedAcrossUsers
            }
        }
        if !target.isFixedPreviewLabel,
           target.snippetText.count >= config.minRepeatedMessageLength,
           target.snippetText.count < config.crossUserMinLength {
            if Self.quoteFieldRepeatsInHistory(
                state.quoteHistory,
                current: target,
                select: { ($0.snippetText, $0.snippetFingerprint) },
                allowedRepeats: Self.allowedShortSnippetSenderQuoteRepeatsPerSender,
                config: config
            ) {
                return .repeatedMessage
            }
            if trackCrossUser,
               crossUserQuoteFieldRepeats(
                   senderKey: senderKey,
                   current: target,
                   select: { ($0.snippetText, $0.snippetFingerprint) },
                   allowedRepeats: Self.crossUserShortSnippetQuoteAllowedRepeats,
                   config: config,
                   budget: &crossUserBudget,
                   memo: &crossUserMemo
               ) {
                return .repeatedAcrossUsers
            }
        }
        return nil
    }

    private static func quoteFieldMatches(
        earlierText: [Int],
        earlierFingerprint: Fingerprint?,
        currentText: [Int],
        currentFingerprint: Fingerprint?,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        cache: inout FieldMatchCache,
        failedComparisonsBySender: inout [String: Int],
        failedAlignmentsBySender: inout [String: Int],
        senderKey: String?
    ) -> Bool {
        let match = prepareTextMatch(
            earlierText: earlierText,
            earlierFingerprint: earlierFingerprint,
            currentText: currentText,
            currentFingerprint: currentFingerprint,
            config: config,
            budget: budget,
            cache: &cache,
            failedComparisonsBySender: failedComparisonsBySender,
            failedAlignmentsBySender: failedAlignmentsBySender,
            senderKey: senderKey
        )
        return resolveAlignment(
            match,
            earlierText: earlierText,
            config: config,
            budget: &budget,
            cache: &cache,
            failedComparisonsBySender: &failedComparisonsBySender,
            failedAlignmentsBySender: &failedAlignmentsBySender,
            senderKey: senderKey
        )
    }

    private static func quoteFieldRepeatsInHistory(
        _ history: [QuoteTarget],
        current: QuoteTarget,
        select: (QuoteTarget) -> ([Int], Fingerprint?),
        allowedRepeats: Int,
        config: RepetitionConfig
    ) -> Bool {
        let (currentText, currentFP) = select(current)
        var budget = ComparisonBudget(comparisons: .max, alignments: .max)
        var memo = QuoteMatchMemo()
        var matches = 0
        for earlier in history {
            guard abs(earlier.time - current.time) <= config.historyWindow,
                  !earlier.isFixedPreviewLabel else { continue }
            let (earlierText, earlierFP) = select(earlier)
            if quoteFieldMatches(
                earlierText: earlierText,
                earlierFingerprint: earlierFP,
                currentText: currentText,
                currentFingerprint: currentFP,
                config: config,
                budget: &budget,
                cache: &memo.snippet,
                failedComparisonsBySender: &memo.failedSnippetComparisonsBySender,
                failedAlignmentsBySender: &memo.failedAlignmentsBySender,
                senderKey: nil
            ) {
                matches += 1
                if matches > allowedRepeats { return true }
            }
        }
        return false
    }

    private func crossUserQuoteFieldRepeats(
        senderKey: String,
        current: QuoteTarget,
        select: (QuoteTarget) -> ([Int], Fingerprint?),
        allowedRepeats: Int,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo
    ) -> Bool {
        let (currentText, currentFP) = select(current)
        var matchedSenders = Set<String>()
        for entry in recentQuotes.reversed() {
            guard entry.senderKey != senderKey,
                  !matchedSenders.contains(entry.senderKey),
                  !entry.target.isFixedPreviewLabel,
                  abs(entry.target.time - current.time) <= config.historyWindow else { continue }
            let (earlierText, earlierFP) = select(entry.target)
            guard Self.quoteFieldMatches(
                earlierText: earlierText,
                earlierFingerprint: earlierFP,
                currentText: currentText,
                currentFingerprint: currentFP,
                config: config,
                budget: &budget,
                cache: &memo.snippet,
                failedComparisonsBySender: &memo.failedSnippetComparisonsBySender,
                failedAlignmentsBySender: &memo.failedAlignmentsBySender,
                senderKey: entry.senderKey
            ) else { continue }
            matchedSenders.insert(entry.senderKey)
            if matchedSenders.count > allowedRepeats { return true }
        }
        return false
    }

    private static func shouldRequireSenderMatch(
        earlier: QuoteTarget,
        current: QuoteTarget,
        config: RepetitionConfig
    ) -> Bool {
        current.isFixedPreviewLabel ||
            earlier.isFixedPreviewLabel ||
            current.snippetText.count < config.crossUserMinLength ||
            earlier.snippetText.count < config.crossUserMinLength
    }

    private static func quoteCopies(
        in history: [QuoteTarget],
        matching current: QuoteTarget,
        config: RepetitionConfig
    ) -> Int {
        var budget = ComparisonBudget(comparisons: .max, alignments: .max)
        var memo = QuoteMatchMemo()
        return history.filter { earlier in
            quoteTargetsMatch(
                earlier,
                current,
                requireSenderMatch: shouldRequireSenderMatch(earlier: earlier, current: current, config: config),
                config: config,
                budget: &budget,
                memo: &memo,
                entrySenderKey: nil
            )
        }.count
    }

    private func crossUserQuoteRepeats(
        senderKey: String,
        matching current: QuoteTarget,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo
    ) -> Bool {
        var copies = 0
        var matchedSenders = Set<String>()
        let crossUserLimit = current.isFixedPreviewLabel
            ? Self.crossUserFixedPreviewQuoteAllowedRepeats
            : Self.crossUserQuoteAllowedRepeats
        for entry in recentQuotes.reversed() {
            guard entry.senderKey != senderKey else { continue }
            guard !matchedSenders.contains(entry.senderKey) else { continue }
            let earlier = entry.target
            guard Self.quoteTargetsMatch(
                earlier,
                current,
                requireSenderMatch: Self.shouldRequireSenderMatch(earlier: earlier, current: current, config: config),
                config: config,
                budget: &budget,
                memo: &memo,
                entrySenderKey: entry.senderKey
            ) else { continue }
            matchedSenders.insert(entry.senderKey)
            copies += 1
            if copies > crossUserLimit { return true }
        }
        return false
    }

    private static func senderQuoteRepeatsPerSenderExceeded(
        _ current: QuoteTarget,
        in history: [QuoteTarget],
        config: RepetitionConfig
    ) -> (exceeded: Bool, unsuffixedBaseMatches: Int) {
        var budget = ComparisonBudget(comparisons: .max, alignments: .max)
        var memo = QuoteMatchMemo()
        var allMatches = 0
        var unsuffixedBaseMatches = 0
        var shortSnippetMatches = 0
        let checkShortSnippets = !current.isFixedPreviewLabel && current.snippetText.count < config.crossUserMinLength
        for earlier in history {
            let sameSuffixMode = earlier.hasPeerSuffix == current.hasPeerSuffix
            let matched: Bool
            if sameSuffixMode {
                matched = senderTargetsMatch(
                    earlier,
                    current,
                    config: config,
                    budget: &budget,
                    memo: &memo,
                    entrySenderKey: nil
                )
            } else {
                matched = senderBaseTargetsMatch(
                    earlier,
                    current,
                    config: config,
                    budget: &budget,
                    memo: &memo,
                    entrySenderKey: nil
                )
            }
            guard matched else { continue }
            if !earlier.hasPeerSuffix {
                unsuffixedBaseMatches += 1
            }
            allMatches += 1
            if allMatches > allowedSenderQuoteRepeatsPerSender {
                return (true, unsuffixedBaseMatches)
            }
            if sameSuffixMode,
               checkShortSnippets,
               !earlier.isFixedPreviewLabel,
               earlier.snippetText.count < config.crossUserMinLength {
                shortSnippetMatches += 1
                if shortSnippetMatches > allowedShortSnippetSenderQuoteRepeatsPerSender {
                    return (true, unsuffixedBaseMatches)
                }
            }
        }
        return (false, unsuffixedBaseMatches)
    }

    private static func homonymBucketMatches(
        _ bucket: HomonymBaseBucket,
        current: QuoteTarget,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo
    ) -> Bool {
        guard bucket.timestamps.contains(where: { abs($0 - current.time) <= config.historyWindow }) else {
            return false
        }
        return quoteSenderFieldMatches(
            earlierTime: current.time,
            earlierText: bucket.representative.senderBaseText,
            earlierFingerprint: bucket.representative.senderBaseFingerprint,
            currentTime: current.time,
            currentText: current.senderBaseText,
            currentFingerprint: current.senderBaseFingerprint,
            minLength: config.minRepeatedMessageLength,
            config: config,
            budget: &budget,
            cache: &memo.senderBase,
            failedComparisonsBySender: &memo.failedSenderComparisonsBySender,
            failedAlignmentsBySender: &memo.failedAlignmentsBySender,
            entrySenderKey: nil
        )
    }

    private static func inspectHomonymQuoteBuckets(
        _ current: QuoteTarget,
        in buckets: [HomonymBaseBucket],
        unsuffixedBaseMatches: Int,
        config: RepetitionConfig
    ) -> (exceeded: Bool, matchedBucketIndex: Int?) {
        guard !buckets.isEmpty,
              current.senderBaseText.count >= config.minRepeatedMessageLength else {
            return (false, nil)
        }
        var budget = ComparisonBudget(comparisons: .max, alignments: .max)
        var memo = QuoteMatchMemo()
        var matches = unsuffixedBaseMatches
        var matchedBucketIndex: Int?
        for index in buckets.indices.reversed() {
            guard homonymBucketMatches(
                buckets[index],
                current: current,
                config: config,
                budget: &budget,
                memo: &memo
            ) else {
                continue
            }
            if matchedBucketIndex == nil {
                matchedBucketIndex = index
            }
            for earlierTime in buckets[index].timestamps where abs(earlierTime - current.time) <= config.historyWindow {
                matches += 1
                if matches > allowedSenderQuoteRepeatsPerSender {
                    return (true, matchedBucketIndex)
                }
            }
        }
        return (false, matchedBucketIndex)
    }

    private static func appendHomonymQuote(
        _ target: QuoteTarget,
        at bucketIndex: Int?,
        into buckets: inout [HomonymBaseBucket],
        config: RepetitionConfig
    ) {
        guard target.hasPeerSuffix,
              target.senderBaseText.count >= config.minRepeatedMessageLength else {
            return
        }
        let timestampCap = config.historySize * 3
        if let bucketIndex, buckets.indices.contains(bucketIndex) {
            buckets[bucketIndex].timestamps.append(target.time)
            while buckets[bucketIndex].timestamps.count > timestampCap,
                  let oldestIndex = buckets[bucketIndex].timestamps.indices.min(by: {
                      buckets[bucketIndex].timestamps[$0] < buckets[bucketIndex].timestamps[$1]
                  }) {
                buckets[bucketIndex].timestamps.remove(at: oldestIndex)
            }
            return
        }
        buckets.append(HomonymBaseBucket(representative: target, timestamps: [target.time]))
        if buckets.count > maxPerSenderHomonymBuckets,
           let oldestIndex = buckets.indices.min(by: {
               (buckets[$0].timestamps.max() ?? .leastNormalMagnitude) <
                   (buckets[$1].timestamps.max() ?? .leastNormalMagnitude)
           }) {
            buckets.remove(at: oldestIndex)
        }
    }

    private func crossUserSenderQuoteRepeats(
        senderKey: String,
        matching current: QuoteTarget,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo
    ) -> Bool {
        var fixedPreviewSenders = Set<String>()
        var nonFixedPreviewSenders = Set<String>()
        var shortSnippetSenders = Set<String>()
        var seenLongSnippets = Set<[Int]>()
        var longSnippetSenders = Set<String>()
        var homonymBaseSenders = Set<String>()

        for entry in recentQuotes.reversed() {
            guard entry.senderKey != senderKey else { continue }
            guard entry.target.isFixedPreviewLabel == current.isFixedPreviewLabel else { continue }

            let sameSuffixMode = entry.target.hasPeerSuffix == current.hasPeerSuffix
            let conflictingSuffixes = Self.hasConflictingPeerSuffixes(entry.target, current)
            let useBaseComparison = conflictingSuffixes || !sameSuffixMode
            let trackHomonymBase = current.senderBaseText.count >= config.minRepeatedMessageLength &&
                entry.target.senderBaseText.count >= config.minRepeatedMessageLength
            let needHomonymSender = trackHomonymBase && !homonymBaseSenders.contains(entry.senderKey)

            let needNormalCheck: Bool
            if useBaseComparison {
                needNormalCheck = false
            } else if current.isFixedPreviewLabel {
                needNormalCheck = !fixedPreviewSenders.contains(entry.senderKey)
            } else if current.snippetText.count < config.crossUserMinLength {
                if entry.target.snippetText.count < config.crossUserMinLength {
                    needNormalCheck = !shortSnippetSenders.contains(entry.senderKey)
                } else {
                    needNormalCheck = !nonFixedPreviewSenders.contains(entry.senderKey)
                }
            } else {
                let needLongSnippetSender = longSnippetSenders.count <= Self.crossUserSenderQuoteAllowedRepeats &&
                    entry.target.snippetText.count >= config.crossUserMinLength &&
                    !longSnippetSenders.contains(entry.senderKey)
                let needSender = !nonFixedPreviewSenders.contains(entry.senderKey) || needLongSnippetSender
                let needSnippet = entry.target.snippetText.count >= config.crossUserMinLength && (
                    seenLongSnippets.count <= Self.crossUserLongSnippetDistinctTargetsAllowed
                        ? !seenLongSnippets.contains(entry.target.snippetText)
                        : (entry.target.snippetText == current.snippetText && !seenLongSnippets.contains(current.snippetText))
                )
                needNormalCheck = needSender || needSnippet
            }

            // Skip entries from senders/targets already recorded in every set this entry
            // could update, so repeated distinct-snippet replies by one Sybil cannot burn
            // the alignment budget before reaching later distinct Sybils.
            guard needNormalCheck || needHomonymSender else { continue }

            if useBaseComparison {
                if needHomonymSender,
                   Self.senderBaseTargetsMatch(
                       entry.target,
                       current,
                       config: config,
                       budget: &budget,
                       memo: &memo,
                       entrySenderKey: entry.senderKey
                   ) {
                    homonymBaseSenders.insert(entry.senderKey)
                    if homonymBaseSenders.count > Self.crossUserHomonymQuoteAllowedRepeats {
                        return true
                    }
                }
                continue
            }

            guard Self.senderTargetsMatch(
                entry.target,
                current,
                config: config,
                budget: &budget,
                memo: &memo,
                entrySenderKey: entry.senderKey
            ) else { continue }

            if trackHomonymBase {
                homonymBaseSenders.insert(entry.senderKey)
                if homonymBaseSenders.count > Self.crossUserHomonymQuoteAllowedRepeats {
                    return true
                }
            }

            if current.isFixedPreviewLabel {
                fixedPreviewSenders.insert(entry.senderKey)
                if fixedPreviewSenders.count > Self.crossUserFixedPreviewQuoteAllowedRepeats {
                    return true
                }
                continue
            }

            nonFixedPreviewSenders.insert(entry.senderKey)
            if nonFixedPreviewSenders.count > Self.crossUserCombinedSenderQuoteAllowedRepeats {
                return true
            }

            if current.snippetText.count < config.crossUserMinLength {
                if entry.target.snippetText.count < config.crossUserMinLength {
                    shortSnippetSenders.insert(entry.senderKey)
                    if shortSnippetSenders.count > Self.crossUserSenderQuoteAllowedRepeats {
                        return true
                    }
                }
            } else if entry.target.snippetText.count >= config.crossUserMinLength {
                if seenLongSnippets.count <= Self.crossUserLongSnippetDistinctTargetsAllowed ||
                    entry.target.snippetText == current.snippetText {
                    seenLongSnippets.insert(entry.target.snippetText)
                }
                longSnippetSenders.insert(entry.senderKey)
            }
        }

        if !current.isFixedPreviewLabel,
           current.snippetText.count >= config.crossUserMinLength,
           !seenLongSnippets.contains(current.snippetText),
           seenLongSnippets.count > Self.crossUserLongSnippetDistinctTargetsAllowed,
           longSnippetSenders.count > Self.crossUserSenderQuoteAllowedRepeats {
            return true
        }
        return false
    }

    private static func trailingHex4Suffix(in scalars: [Int]) -> ArraySlice<Int>? {
        guard scalars.count > 5 else { return nil }
        let suffix = scalars.suffix(5)
        guard suffix.first == 0x23 else { return nil }
        for scalar in suffix.dropFirst() {
            let isDigit = (0x30...0x39).contains(scalar)
            let isLowerHex = (0x61...0x66).contains(scalar)
            guard isDigit || isLowerHex else { return nil }
        }
        return suffix
    }

    private static func hasConflictingPeerSuffixes(_ earlier: QuoteTarget, _ current: QuoteTarget) -> Bool {
        guard earlier.hasPeerSuffix, current.hasPeerSuffix else {
            return false
        }
        return earlier.senderText.suffix(5) != current.senderText.suffix(5)
    }

    private static func quoteSenderFieldMatches(
        earlierTime: TimeInterval,
        earlierText: [Int],
        earlierFingerprint: Fingerprint?,
        currentTime: TimeInterval,
        currentText: [Int],
        currentFingerprint: Fingerprint?,
        minLength: Int,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        cache: inout FieldMatchCache,
        failedComparisonsBySender: inout [String: Int],
        failedAlignmentsBySender: inout [String: Int],
        entrySenderKey: String?
    ) -> Bool {
        guard abs(earlierTime - currentTime) <= config.historyWindow,
              earlierText.count >= minLength,
              currentText.count >= minLength else {
            return false
        }
        if currentText.count < config.crossUserMinLength ||
            earlierText.count < config.crossUserMinLength {
            return earlierText == currentText
        }
        return quoteFieldMatches(
            earlierText: earlierText,
            earlierFingerprint: earlierFingerprint,
            currentText: currentText,
            currentFingerprint: currentFingerprint,
            config: config,
            budget: &budget,
            cache: &cache,
            failedComparisonsBySender: &failedComparisonsBySender,
            failedAlignmentsBySender: &failedAlignmentsBySender,
            senderKey: entrySenderKey
        )
    }

    private static func senderTargetsMatch(
        _ earlier: QuoteTarget,
        _ current: QuoteTarget,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo,
        entrySenderKey: String?
    ) -> Bool {
        guard !hasConflictingPeerSuffixes(earlier, current) else { return false }
        return quoteSenderFieldMatches(
            earlierTime: earlier.time,
            earlierText: earlier.senderText,
            earlierFingerprint: earlier.senderFingerprint,
            currentTime: current.time,
            currentText: current.senderText,
            currentFingerprint: current.senderFingerprint,
            minLength: 0,
            config: config,
            budget: &budget,
            cache: &memo.sender,
            failedComparisonsBySender: &memo.failedSenderComparisonsBySender,
            failedAlignmentsBySender: &memo.failedAlignmentsBySender,
            entrySenderKey: entrySenderKey
        )
    }

    private static func senderBaseTargetsMatch(
        _ earlier: QuoteTarget,
        _ current: QuoteTarget,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo,
        entrySenderKey: String?
    ) -> Bool {
        quoteSenderFieldMatches(
            earlierTime: earlier.time,
            earlierText: earlier.senderBaseText,
            earlierFingerprint: earlier.senderBaseFingerprint,
            currentTime: current.time,
            currentText: current.senderBaseText,
            currentFingerprint: current.senderBaseFingerprint,
            minLength: config.minRepeatedMessageLength,
            config: config,
            budget: &budget,
            cache: &memo.senderBase,
            failedComparisonsBySender: &memo.failedSenderComparisonsBySender,
            failedAlignmentsBySender: &memo.failedAlignmentsBySender,
            entrySenderKey: entrySenderKey
        )
    }

    private func hasTrackedCrossUserQuote(
        senderKey: String,
        matching current: QuoteTarget,
        config: RepetitionConfig
    ) -> Bool {
        var budget = ComparisonBudget(
            comparisons: config.crossUserMaxComparisons,
            alignments: config.crossUserMaxAlignments
        )
        var memo = QuoteMatchMemo()
        for entry in recentQuotes.reversed() where entry.senderKey == senderKey {
            // Keep tracking distinct >=10-scalar quotedSenders even when a sender reuses a
            // >=16-scalar snippet previously quoted under another name, so a benign decoy
            // cannot suppress recording the ad sender in `recentQuotes`.
            let requireSenderMatch = Self.shouldRequireSenderMatch(
                earlier: entry.target,
                current: current,
                config: config
            ) || entry.target.senderText.count >= config.minRepeatedMessageLength ||
                current.senderText.count >= config.minRepeatedMessageLength
            if Self.quoteTargetsMatch(
                entry.target,
                current,
                requireSenderMatch: requireSenderMatch,
                config: config,
                budget: &budget,
                memo: &memo,
                entrySenderKey: nil
            ) {
                return true
            }
        }
        return false
    }

    private struct FieldMatchCache {
        var results: [[Int]: Bool] = [:]
        var hasPositiveResult = false
        var positions: [Int: [Int]]?
    }

    private struct QuoteMatchMemo {
        var snippet = FieldMatchCache()
        var sender = FieldMatchCache()
        var senderBase = FieldMatchCache()
        var failedSnippetComparisonsBySender: [String: Int] = [:]
        var failedSenderComparisonsBySender: [String: Int] = [:]
        var failedAlignmentsBySender: [String: Int] = [:]
    }

    private enum ResolvedTextMatch {
        case matched
        case noMatch
        case needsAlignment(Fingerprint, Fingerprint)
    }

    private static func quoteTargetsMatch(
        _ earlier: QuoteTarget,
        _ current: QuoteTarget,
        requireSenderMatch: Bool,
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        memo: inout QuoteMatchMemo,
        entrySenderKey: String?
    ) -> Bool {
        guard abs(earlier.time - current.time) <= config.historyWindow else { return false }
        if requireSenderMatch,
           hasConflictingPeerSuffixes(earlier, current) {
            return false
        }
        // Run cheap length and trigram gates for every required field before
        // spending alignment budget on either, so decoy snippets with mismatched
        // senders cannot drain `budget.alignments`.
        let snippetMatch = prepareTextMatch(
            earlierText: earlier.snippetText,
            earlierFingerprint: earlier.snippetFingerprint,
            currentText: current.snippetText,
            currentFingerprint: current.snippetFingerprint,
            config: config,
            budget: budget,
            cache: &memo.snippet,
            failedComparisonsBySender: memo.failedSnippetComparisonsBySender,
            failedAlignmentsBySender: memo.failedAlignmentsBySender,
            senderKey: entrySenderKey
        )
        if case .noMatch = snippetMatch { return false }
        let senderMatch: ResolvedTextMatch
        if requireSenderMatch {
            if current.senderText.count < config.crossUserMinLength ||
                earlier.senderText.count < config.crossUserMinLength {
                senderMatch = earlier.senderText == current.senderText ? .matched : .noMatch
            } else {
                senderMatch = prepareTextMatch(
                    earlierText: earlier.senderText,
                    earlierFingerprint: earlier.senderFingerprint,
                    currentText: current.senderText,
                    currentFingerprint: current.senderFingerprint,
                    config: config,
                    budget: budget,
                    cache: &memo.sender,
                    failedComparisonsBySender: memo.failedSenderComparisonsBySender,
                    failedAlignmentsBySender: memo.failedAlignmentsBySender,
                    senderKey: entrySenderKey
                )
            }
            if case .noMatch = senderMatch { return false }
        } else {
            senderMatch = .matched
        }
        guard resolveAlignment(
            senderMatch,
            earlierText: earlier.senderText,
            config: config,
            budget: &budget,
            cache: &memo.sender,
            failedComparisonsBySender: &memo.failedSenderComparisonsBySender,
            failedAlignmentsBySender: &memo.failedAlignmentsBySender,
            senderKey: entrySenderKey
        ) else {
            return false
        }
        return resolveAlignment(
            snippetMatch,
            earlierText: earlier.snippetText,
            config: config,
            budget: &budget,
            cache: &memo.snippet,
            failedComparisonsBySender: &memo.failedSnippetComparisonsBySender,
            failedAlignmentsBySender: &memo.failedAlignmentsBySender,
            senderKey: entrySenderKey
        )
    }

    private static func prepareTextMatch(
        earlierText: [Int],
        earlierFingerprint: Fingerprint?,
        currentText: [Int],
        currentFingerprint: Fingerprint?,
        config: RepetitionConfig,
        budget: ComparisonBudget,
        cache: inout FieldMatchCache,
        failedComparisonsBySender: [String: Int],
        failedAlignmentsBySender: [String: Int],
        senderKey: String?
    ) -> ResolvedTextMatch {
        if earlierText == currentText { return .matched }
        if budget.isSpent && !cache.hasPositiveResult { return .noMatch }
        if let cached = cache.results[earlierText] {
            return cached ? .matched : .noMatch
        }
        guard !budget.isSpent else { return .noMatch }
        if let senderKey,
           failedAlignmentsBySender[senderKey, default: 0] >= maxFailedQuoteAlignmentsPerSender ||
            failedComparisonsBySender[senderKey, default: 0] >= maxFailedQuoteComparisonsPerSender {
            return .noMatch
        }
        guard let aFP = earlierFingerprint,
              let bFP = currentFingerprint,
              earlierText.count >= config.minRepeatedMessageLength,
              currentText.count >= config.minRepeatedMessageLength,
              lengthsCanMatch(aFP.text.count, bFP.text.count, config: config) else {
            cache.results[earlierText] = false
            return .noMatch
        }
        let overlap = RepetitionDetector.trigramOverlap(aFP.trigrams, bFP.trigrams)
        guard overlap >= config.minSharedTrigrams else {
            cache.results[earlierText] = false
            return .noMatch
        }
        return .needsAlignment(aFP, bFP)
    }

    private static func resolveAlignment(
        _ match: ResolvedTextMatch,
        earlierText: [Int],
        config: RepetitionConfig,
        budget: inout ComparisonBudget,
        cache: inout FieldMatchCache,
        failedComparisonsBySender: inout [String: Int],
        failedAlignmentsBySender: inout [String: Int],
        senderKey: String?
    ) -> Bool {
        switch match {
        case .matched:
            return true
        case .noMatch:
            return false
        case let .needsAlignment(earlier, current):
            guard !budget.isSpent else { return false }
            budget.comparisons -= 1
            let positions = cache.positions ?? RepetitionDetector.positions(current.text)
            cache.positions = positions
            let matched: Bool
            if Double(RepetitionDetector.alignmentUpperBound(
                earlier.text,
                current.text,
                positionsInB: positions,
                maxPeaks: config.maxAlignmentPeaks
            )) / Double(max(earlier.text.count, current.text.count)) >= config.repeatedMessageSimilarity {
                budget.alignments -= 1
                matched = RepetitionDetector.crossSimilarity(
                    earlier.text,
                    current.text,
                    maxPeaks: config.maxAlignmentPeaks,
                    minRun: config.minPeakRun
                ) >= config.repeatedMessageSimilarity
                if !matched {
                    budget.failedAlignments -= 1
                    if let senderKey {
                        failedAlignmentsBySender[senderKey, default: 0] += 1
                    }
                }
            } else {
                matched = false
                if let senderKey {
                    failedComparisonsBySender[senderKey, default: 0] += 1
                }
            }
            cache.results[earlierText] = matched
            if matched {
                cache.hasPositiveResult = true
            }
            return matched
        }
    }

    private static func hasRepeatedCharacters(_ text: [Int], config: RepetitionConfig) -> Bool {
        text.count >= config.minRepeatedCharactersLength &&
            RepetitionDetector.selfSimilarity(text, reaches: config.repeatedCharactersThreshold)
    }

    private static func makeFingerprint(_ text: [Int], time: TimeInterval, config: RepetitionConfig) -> Fingerprint {
        let compared = text.count > config.maxComparedLength ? Array(text.prefix(config.maxComparedLength)) : text
        return Fingerprint(
            time: time,
            text: compared,
            trigrams: RepetitionDetector.trigrams(compared)
        )
    }

    private static func repeatsHistory(
        _ history: [Fingerprint],
        length: Int,
        message: Fingerprint,
        allowedRepeats: Int,
        config: RepetitionConfig
    ) -> Bool {
        guard length >= config.minRepeatedMessageLength else { return false }
        // At most `historySize` comparisons, so no budget is needed.
        var budget = ComparisonBudget(comparisons: .max, alignments: .max)
        let copies = history.filter { earlier in
            let overlap = RepetitionDetector.trigramOverlap(earlier.trigrams, message.trigrams)
            return isNearCopy(earlier, message, sharedTrigrams: overlap, config: config, budget: &budget)
        }.count
        return copies > allowedRepeats
    }

    /// Work left for comparing one message: pairs that get past the trigram
    /// check, pairs that need the full alignment, and failed quote alignments.
    private struct ComparisonBudget {
        var comparisons: Int
        var alignments: Int
        var failedAlignments: Int = .max
        /// The message's character positions, built when a bound first needs them.
        var positions: [Int: [Int]]?

        var isSpent: Bool { comparisons <= 0 || alignments <= 0 || failedAlignments <= 0 }
    }

    /// The cheap checks (time, length, `sharedTrigrams`, their
    /// `trigramOverlap`) cost nothing from `budget`; the diagonal bound spends
    /// a comparison and `align` an alignment.
    private static func isNearCopy(
        _ earlier: Fingerprint,
        _ message: Fingerprint,
        sharedTrigrams: Double,
        config: RepetitionConfig,
        budget: inout ComparisonBudget
    ) -> Bool {
        let longer = max(earlier.text.count, message.text.count)
        guard abs(earlier.time - message.time) <= config.historyWindow,
              lengthsCanMatch(earlier.text.count, message.text.count, config: config),
              sharedTrigrams >= config.minSharedTrigrams
        else { return false }
        budget.comparisons -= 1
        let positions = budget.positions ?? RepetitionDetector.positions(message.text)
        budget.positions = positions
        // The bound is symmetric, so it indexes the message, not each earlier text.
        guard Double(RepetitionDetector.alignmentUpperBound(
                  earlier.text,
                  message.text,
                  positionsInB: positions,
                  maxPeaks: config.maxAlignmentPeaks
              )) / Double(longer) >= config.repeatedMessageSimilarity
        else { return false }
        budget.alignments -= 1
        return RepetitionDetector.crossSimilarity(
            earlier.text,
            message.text,
            maxPeaks: config.maxAlignmentPeaks,
            minRun: config.minPeakRun
        ) >= config.repeatedMessageSimilarity
    }

    // Cross-similarity is bounded by shorter/longer, so skip pairs that can never reach it.
    private static func lengthsCanMatch(_ a: Int, _ b: Int, config: RepetitionConfig) -> Bool {
        guard max(a, b) > 0 else { return false }
        return Double(min(a, b)) / Double(max(a, b)) >= config.repeatedMessageSimilarity
    }

    private func admitRate(
        _ state: inout SenderState,
        content: String,
        characterSource: Substring,
        time: TimeInterval,
        isText: Bool
    ) -> SpamVerdict {
        let characters = isText ? Double(characterSource.unicodeScalars.count) : 0
        let links = isText ? Double(LinkCounter.count(content)) : 0
        switch state.rate.tryAdmit(at: time, costs: [1, characters, links]) {
        case nil: return .allowed
        case 0: return .messageRate
        case 1: return .characterRate
        default: return .linkRate
        }
    }

    // MARK: - Bookkeeping

    /// Drops the least recently active senders once over `limit`, in one pass
    /// down to 3/4 of it so the sort runs rarely.
    private func evictSendersIfNeeded(limit: Int) {
        guard senders.count > limit else { return }
        let keep = max(1, (limit * 3) / 4)
        let evicted = senders
            .sorted { $0.value.lastActive < $1.value.lastActive }
            .prefix(senders.count - keep)
        for (key, _) in evicted { senders.removeValue(forKey: key) }
    }

    private func remember(_ verdict: SpamVerdict, for messageID: String, limit: Int) {
        verdicts[messageID] = verdict
        verdictOrder.append(messageID)
        while verdictOrder.count - verdictHead > limit {
            verdicts.removeValue(forKey: verdictOrder[verdictHead])
            verdictHead += 1
        }
        // Compact once the consumed prefix dominates, keeping appends amortized O(1).
        if verdictHead > limit {
            verdictOrder.removeFirst(verdictHead)
            verdictHead = 0
        }
    }
}
