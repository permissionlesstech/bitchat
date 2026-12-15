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
    private struct Fingerprint {
        let time: TimeInterval
        let text: [Int]
        let trigrams: [Int]
    }

    private struct SharedEntry {
        let senderKey: String
        let fingerprint: Fingerprint
    }

    private struct SenderState {
        var rate: TokenBucketSchedule
        var history: [Fingerprint] = []
        var lastActive: UInt64
    }

    private struct TrigramPostingList {
        private var sequences: [Int] = []
        private var head = 0

        var isEmpty: Bool { head >= sequences.count }

        mutating func append(_ sequence: Int) {
            sequences.append(sequence)
        }

        mutating func popFirst() {
            guard head < sequences.count else { return }
            head &+= 1
            if head >= sequences.count {
                sequences.removeAll(keepingCapacity: false)
                head = 0
            } else if head >= 16 && head &* 2 >= sequences.count {
                sequences.removeFirst(head)
                head = 0
            }
        }

        func forEach(_ body: (Int) -> Void) {
            for idx in head..<sequences.count {
                body(sequences[idx])
            }
        }
    }

    private let lock = NSLock()
    private let clock: () -> Date
    private var _enabled = true
    private var _config: SpamFilterConfig
    private var senders: [String: SenderState] = [:]
    private var activity: UInt64 = 0
    /// Recent texts from every sender, for the cross-user repeat check.
    private var recentTexts: [SharedEntry] = []
    private var recentTextsHead = 0
    /// Sequence number of `recentTexts[recentTextsHead]`; entries are numbered in arrival order.
    private var recentTextsStart = 0
    /// Trigram hash to the sequence numbers of the recent texts containing it,
    /// oldest first, so a message only meets the texts it shares trigrams with.
    private var recentTrigrams: [Int: TrigramPostingList] = [:]
    /// Reused under `lock` across `repeatsOtherSenders` calls to avoid per-message allocations.
    private var sharedCountsScratch: [Int] = []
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
        checkCore(
            senderKey: senderKey,
            messageID: message.id,
            content: message.content,
            timestamp: message.timestamp,
            isText: !Self.isMeshAttachment(message),
            allowReactionExemption: message.sender != "system"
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
        checkCore(
            senderKey: senderKey,
            messageID: messageID,
            content: content,
            timestamp: timestamp,
            isText: isText,
            allowReactionExemption: true
        )
    }

    private func checkCore(
        senderKey: String,
        messageID: String,
        content: String,
        timestamp: Date,
        isText: Bool,
        allowReactionExemption: Bool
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
        let effectiveIsText = isText && !(allowReactionExemption && Self.isReactionControl(content))
        let text = effectiveIsText ? RepetitionDetector.normalize(content, maxLength: repetition.maxAnalyzedLength) : nil
        var fingerprint: Fingerprint?
        if let text { fingerprint = makeFingerprint(text, time: time, config: repetition) }

        let verdict: SpamVerdict
        if let text, let fingerprint {
            if hasRepeatedCharacters(text, config: repetition) {
                verdict = .repeatedCharacters
            } else if repeatsHistory(state, length: text.count, message: fingerprint, config: repetition) {
                verdict = .repeatedMessage
            } else if repeatsOtherSenders(senderKey, length: text.count, message: fingerprint, config: repetition) {
                verdict = .repeatedAcrossUsers
            } else {
                verdict = admitRate(&state, content: content, time: time, isText: effectiveIsText)
            }
            state.history.append(fingerprint)
            if state.history.count > repetition.historySize {
                state.history.removeFirst(state.history.count - repetition.historySize)
            }
            if text.count >= repetition.crossUserMinLength {
                rememberRecentText(SharedEntry(senderKey: senderKey, fingerprint: fingerprint), limit: repetition.crossUserHistorySize)
            }
        } else {
            verdict = admitRate(&state, content: content, time: time, isText: effectiveIsText)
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

    private static let maxReactionControlScalars = 80

    /// Messages with `sender == "system"` are never collapsed into reaction
    /// chips in the UI and render visibly as notices, so a remote peer with
    /// that nickname must stay subject to text and content filters.
    static func isReactionControl(_ message: BitchatMessage) -> Bool {
        message.sender != "system" && isReactionControl(message.content)
    }

    /// Standalone reaction control payloads (`[react:<id8>:<emoji>]`) carry no
    /// author prose and collapse into reaction chips on the timeline, so only
    /// the message rate applies. The byte/bracket pre-checks skip trimming
    /// allocations for plain non-ASCII messages, the scalar cap keeps
    /// combining bloat out of `emoji` (`Character.count <= 4`), and rejecting
    /// `@` or whitespace inside the parsed fields keeps forged mention/action
    /// spoofs from claiming the reaction exemption.
    private static func isReactionControl(_ content: String) -> Bool {
        let utf8 = content.utf8
        guard utf8.count <= maxReactionControlScalars * 4,
              utf8.contains(0x5B), // '['
              content.unicodeScalars.count <= maxReactionControlScalars,
              let parsed = MessageInteractionCodec.parseReaction(from: content) else {
            return false
        }
        return !hasDisallowedReactionFieldScalar(parsed.targetShortID)
            && !hasDisallowedReactionFieldScalar(parsed.emoji)
    }

    private static func hasDisallowedReactionFieldScalar(_ field: String) -> Bool {
        field.unicodeScalars.contains { $0.value == 0x40 || $0.properties.isWhitespace }
    }

    // MARK: - Checks

    private func clearLocked() {
        senders.removeAll()
        recentTexts.removeAll()
        recentTextsHead = 0
        recentTextsStart = 0
        recentTrigrams.removeAll()
        sharedCountsScratch.removeAll()
        verdicts.removeAll()
        verdictOrder.removeAll()
        verdictHead = 0
        activity = 0
    }

    private func hasRepeatedCharacters(_ text: [Int], config: RepetitionConfig) -> Bool {
        text.count >= config.minRepeatedCharactersLength &&
            RepetitionDetector.selfSimilarity(text, reaches: config.repeatedCharactersThreshold)
    }

    private func makeFingerprint(_ text: [Int], time: TimeInterval, config: RepetitionConfig) -> Fingerprint {
        let compared = text.count > config.maxComparedLength ? Array(text.prefix(config.maxComparedLength)) : text
        return Fingerprint(
            time: time,
            text: compared,
            trigrams: RepetitionDetector.trigrams(compared)
        )
    }

    private func repeatsHistory(_ state: SenderState, length: Int, message: Fingerprint, config: RepetitionConfig) -> Bool {
        guard length >= config.minRepeatedMessageLength else { return false }
        // At most `historySize` comparisons, so no budget is needed.
        var budget = ComparisonBudget(comparisons: .max, alignments: .max)
        var copies = 0
        for earlier in state.history {
            let overlap = RepetitionDetector.trigramOverlap(earlier.trigrams, message.trigrams)
            if isNearCopy(earlier, message, sharedTrigrams: overlap, config: config, budget: &budget) {
                copies += 1
                if copies > config.allowedRepeats { return true }
            }
        }
        return false
    }

    /// Scans newest first, so the comparison budget falls on the oldest texts
    /// if a burst of look-alikes ever exhausts it.
    private func repeatsOtherSenders(_ senderKey: String, length: Int, message: Fingerprint, config: RepetitionConfig) -> Bool {
        guard length >= config.crossUserMinLength else { return false }
        let activeCount = recentTexts.count - recentTextsHead
        guard activeCount > 0 else { return false }
        var copies = 0
        var budget = ComparisonBudget(
            comparisons: config.crossUserMaxComparisons,
            alignments: config.crossUserMaxAlignments
        )
        // Shared distinct trigrams per recent text (by position), from the
        // index: the same counts `trigramOverlap` would find, without visiting
        // unrelated texts.
        if sharedCountsScratch.count < activeCount {
            sharedCountsScratch = [Int](repeating: 0, count: activeCount)
        } else {
            sharedCountsScratch.withUnsafeMutableBufferPointer { shared in
                shared.baseAddress?.initialize(repeating: 0, count: activeCount)
            }
        }
        sharedCountsScratch.withUnsafeMutableBufferPointer { shared in
            for trigram in message.trigrams {
                guard let list = recentTrigrams[trigram] else { continue }
                list.forEach { sequence in
                    shared[sequence &- recentTextsStart] &+= 1
                }
            }
        }
        // Newest first. A zero threshold admits texts that share nothing.
        for offset in stride(from: activeCount - 1, through: 0, by: -1) {
            let sharedCount = sharedCountsScratch[offset]
            guard sharedCount > 0 || config.minSharedTrigrams <= 0 else { continue }
            let entry = recentTexts[recentTextsHead &+ offset]
            guard entry.senderKey != senderKey else { continue }
            guard !budget.isSpent else { break }
            let larger = max(entry.fingerprint.trigrams.count, message.trigrams.count)
            let overlap = larger == 0 ? 1 : Double(sharedCount) / Double(larger)
            guard isNearCopy(entry.fingerprint, message, sharedTrigrams: overlap, config: config, budget: &budget) else { continue }
            copies += 1
            if copies > config.crossUserAllowedRepeats { return true }
        }
        return false
    }

    private func rememberRecentText(_ entry: SharedEntry, limit: Int) {
        let activeCount = recentTexts.count - recentTextsHead
        let sequence = recentTextsStart + activeCount
        recentTexts.append(entry)
        for trigram in entry.fingerprint.trigrams {
            var list = recentTrigrams.removeValue(forKey: trigram) ?? TrigramPostingList()
            list.append(sequence)
            recentTrigrams[trigram] = list
        }
        while recentTexts.count - recentTextsHead > limit {
            let oldest = recentTexts[recentTextsHead]
            recentTextsHead &+= 1
            // The oldest text holds the smallest sequence number in each of its lists.
            for trigram in oldest.fingerprint.trigrams {
                guard var list = recentTrigrams.removeValue(forKey: trigram) else { continue }
                list.popFirst()
                if !list.isEmpty {
                    recentTrigrams[trigram] = list
                }
            }
            recentTextsStart &+= 1
        }
        if recentTextsHead == recentTexts.count {
            recentTexts.removeAll(keepingCapacity: true)
            recentTextsHead = 0
        } else if recentTextsHead >= 64 && recentTextsHead &* 2 >= recentTexts.count {
            recentTexts.removeFirst(recentTextsHead)
            recentTextsHead = 0
        }
    }

    /// Work left for comparing one message: pairs that get past the trigram
    /// check, and of those, pairs that need the full alignment.
    private struct ComparisonBudget {
        var comparisons: Int
        var alignments: Int
        /// The message's character positions, built when a bound first needs them.
        var positions: [Int: [Int]]?

        var isSpent: Bool { comparisons <= 0 || alignments <= 0 }
    }

    /// The cheap checks (time, length, `sharedTrigrams`, their
    /// `trigramOverlap`) cost nothing from `budget`; the diagonal bound spends
    /// a comparison and `align` an alignment.
    private func isNearCopy(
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
            minRun: config.minPeakRun,
            positionsInB: positions
        ) >= config.repeatedMessageSimilarity
    }

    // Cross-similarity is bounded by shorter/longer, so skip pairs that can never reach it.
    private func lengthsCanMatch(_ a: Int, _ b: Int, config: RepetitionConfig) -> Bool {
        guard max(a, b) > 0 else { return false }
        return Double(min(a, b)) / Double(max(a, b)) >= config.repeatedMessageSimilarity
    }

    private func admitRate(_ state: inout SenderState, content: String, time: TimeInterval, isText: Bool) -> SpamVerdict {
        let characters = isText ? Double(content.unicodeScalars.count) : 0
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
