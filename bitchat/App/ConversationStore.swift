//
// ConversationStore.swift
// bitchat
//
// Single source of truth for conversation message state (see
// docs/CONVERSATION-STORE-DESIGN.md). One `Conversation` object per
// `ConversationID`; all mutations flow through the store's intent API and
// every mutation emits a `ConversationChange` after state is consistent.
//
// The store also owns conversation selection: the active public channel and
// the selected private peer (the two UI selection axes) plus the derived
// `selectedConversationID`.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Observation

// MARK: - Conversation

/// A single conversation timeline (`.mesh`, `.geohash`, or `.direct`).
///
/// Observation granularity is per conversation and per property: views observe
/// ONE `Conversation` object, so an append to chat A never invalidates
/// observers of chat B, and unread flips never invalidate timeline observers.
///
/// Mutations are `fileprivate` by design — only `ConversationStore`'s intent
/// API may mutate a conversation, keeping the store the sole writer.
@MainActor
@Observable
final class Conversation: Identifiable {
    let id: ConversationID
    /// Maximum retained messages; oldest are trimmed on overflow.
    let cap: Int

    private(set) var messages: [BitchatMessage] = []
    private(set) var isUnread: Bool = false
    /// Earliest unread message in this conversation (nil when read or when
    /// marked unread manually without a specific unread boundary).
    private(set) var firstUnreadMessageID: String? = nil

    /// Monotonic revision incremented on every timeline mutation (inserts,
    /// removals, upserts, sender rewrites, in-place delivery-status updates,
    /// and mirrored republishes). Tracks `messages` so every timeline mutation
    /// pays only a single observation notification while still giving SwiftUI
    /// views an Equatable value token across in-place `BitchatMessage` status
    /// mutations.
    @ObservationIgnored private var _timelineRevision: UInt64 = 0
    var timelineRevision: UInt64 {
        access(keyPath: \.messages)
        return _timelineRevision
    }

    /// Incrementally-maintained message-ID → logical-index map for O(1)
    /// dedup and delivery-status lookup. Logical indexes are physical array
    /// indexes plus `indexOffset`; trimming from the head advances the offset
    /// instead of rewriting every surviving dictionary entry. This matters
    /// after the 1337-message cap is reached, when every steady-state tail
    /// append evicts one old row.
    ///
    /// Out-of-order inserts and middle removals still reindex only the
    /// affected suffix. Full filtering resets the offset while rebuilding.
    @ObservationIgnored private var indexByMessageID: [String: Int] = [:]
    @ObservationIgnored private var indexOffset = 0

    fileprivate init(id: ConversationID, cap: Int) {
        self.id = id
        self.cap = max(1, cap)
    }

    // MARK: Reads

    func containsMessage(withID messageID: String) -> Bool {
        indexByMessageID[messageID] != nil
    }

    func message(withID messageID: String) -> BitchatMessage? {
        guard let index = physicalIndex(forMessageID: messageID) else { return nil }
        return messages[index]
    }

    /// All message IDs currently in this conversation (unordered).
    var messageIDs: Dictionary<String, Int>.Keys {
        indexByMessageID.keys
    }

    // MARK: Store-internal mutations

    /// Result of an ordered insert. `trimmedMessageIDs` reports messages
    /// evicted by the cap so the store can keep its message-ID →
    /// conversation map exact.
    fileprivate struct InsertResult {
        let inserted: Bool
        let trimmedMessageIDs: [String]

        static let duplicate = InsertResult(inserted: false, trimmedMessageIDs: [])
    }

    fileprivate enum UpsertOutcome {
        case appended(trimmedMessageIDs: [String])
        case updated
    }

    fileprivate struct BatchInsertResult {
        let inserted: [BitchatMessage]
        let trimmedMessageIDs: [String]

        static var empty: BatchInsertResult {
            BatchInsertResult(inserted: [], trimmedMessageIDs: [])
        }
    }

    /// Inserts a batch of messages in timestamp order with a single tracked
    /// `messages` mutation and a single cap trim. Crucial for crowded-room
    /// bursts so one pipeline flush emits one SwiftUI update instead of N.
    fileprivate func insertBatch(_ batch: [BitchatMessage]) -> BatchInsertResult {
        guard !batch.isEmpty else { return .empty }

        // Deduplicate against existing store and within the batch itself.
        var inserted: [BitchatMessage] = []
        inserted.reserveCapacity(batch.count)
        var seenInBatch: Set<String> = []
        if batch.count > 1 {
            seenInBatch.reserveCapacity(batch.count)
        }
        var allInOrderAfterTail = true
        var lastTimestamp = _messages.last?.timestamp

        for message in batch {
            guard indexByMessageID[message.id] == nil else { continue }
            if batch.count > 1, !seenInBatch.insert(message.id).inserted { continue }
            if let prev = lastTimestamp, message.timestamp < prev {
                allInOrderAfterTail = false
            }
            lastTimestamp = message.timestamp
            inserted.append(message)
        }

        guard !inserted.isEmpty else { return .empty }

        var updated: [BitchatMessage]
        var lowestInsertedIndex: Int?

        if allInOrderAfterTail {
            // Fast path: pure append in O(B) with no shifting or sorting.
            updated = _messages
            updated.reserveCapacity(updated.count + inserted.count)
            for message in inserted {
                updated.append(message)
                indexByMessageID[message.id] = indexOffset + updated.count - 1
            }
        } else {
            // Out-of-order batch (e.g. descending Nostr backfill): stably sort
            // only the incoming batch and merge once in O(N + B log B) instead
            // of O(B * N) repeated mid-array `insert(at:)` shifts.
            let sortedBatch = inserted.enumerated().sorted { lhs, rhs in
                if lhs.element.timestamp != rhs.element.timestamp {
                    return lhs.element.timestamp < rhs.element.timestamp
                }
                return lhs.offset < rhs.offset
            }.map(\.element)

            let existing = _messages
            updated = []
            updated.reserveCapacity(existing.count + sortedBatch.count)
            var i = 0
            var j = 0
            while i < existing.count && j < sortedBatch.count {
                if existing[i].timestamp <= sortedBatch[j].timestamp {
                    updated.append(existing[i])
                    i += 1
                } else {
                    if lowestInsertedIndex == nil {
                        lowestInsertedIndex = updated.count
                    }
                    updated.append(sortedBatch[j])
                    j += 1
                }
            }
            if i < existing.count {
                updated.append(contentsOf: existing[i...])
            }
            if j < sortedBatch.count {
                if lowestInsertedIndex == nil {
                    lowestInsertedIndex = updated.count
                }
                updated.append(contentsOf: sortedBatch[j...])
            }
        }

        var trimmedIDs: [String] = []
        if updated.count > cap {
            let overflow = updated.count - cap
            trimmedIDs = updated.prefix(overflow).map(\.id)
            for id in trimmedIDs {
                indexByMessageID.removeValue(forKey: id)
            }
            updated.removeFirst(overflow)
            indexOffset += overflow
            if let lowest = lowestInsertedIndex {
                lowestInsertedIndex = max(0, lowest - overflow)
            }
        }

        if let lowest = lowestInsertedIndex {
            for index in lowest..<updated.count {
                indexByMessageID[updated[index].id] = indexOffset + index
            }
        }

        _timelineRevision &+= 1
        messages = updated
        if let anchorID = _firstUnreadMessageID, !containsMessage(withID: anchorID) {
            firstUnreadMessageID = _isUnread ? updated.first?.id : nil
        }
        return BatchInsertResult(inserted: inserted, trimmedMessageIDs: trimmedIDs)
    }

    /// Inserts a message in timestamp order, deduplicating by message ID.
    /// Fast path appends when the timestamp is >= the current tail;
    /// otherwise a binary search finds the upper-bound insertion point so
    /// arrival order is preserved among equal timestamps.
    /// Reports `inserted: false` if a message with the same ID already exists.
    fileprivate func insert(_ message: BitchatMessage) -> InsertResult {
        guard indexByMessageID[message.id] == nil else { return .duplicate }

        // When at or over cap, stage the append/insert + trim in a local copy
        // so steady-state inserts emit a single observation mutation instead of two.
        if _messages.count >= cap {
            var updated = _messages
            let insertedIndex: Int?
            if let last = updated.last, message.timestamp < last.timestamp {
                let index = Self.insertionIndex(for: message.timestamp, in: updated)
                updated.insert(message, at: index)
                insertedIndex = index
            } else {
                updated.append(message)
                indexByMessageID[message.id] = indexOffset + updated.count - 1
                insertedIndex = nil
            }

            let overflow = updated.count - cap
            let trimmedIDs = updated.prefix(overflow).map(\.id)
            for id in trimmedIDs {
                indexByMessageID.removeValue(forKey: id)
            }
            updated.removeFirst(overflow)
            indexOffset += overflow
            if let insertedIndex {
                let reindexStart = max(0, insertedIndex - overflow)
                for index in reindexStart..<updated.count {
                    indexByMessageID[updated[index].id] = indexOffset + index
                }
            }
            _timelineRevision &+= 1
            messages = updated
            if let anchorID = _firstUnreadMessageID, !containsMessage(withID: anchorID) {
                firstUnreadMessageID = _isUnread ? updated.first?.id : nil
            }
            return InsertResult(inserted: true, trimmedMessageIDs: trimmedIDs)
        }

        if let last = _messages.last, message.timestamp < last.timestamp {
            let index = Self.insertionIndex(for: message.timestamp, in: _messages)
            _timelineRevision &+= 1
            messages.insert(message, at: index)
            reindex(from: index)
        } else {
            _timelineRevision &+= 1
            messages.append(message)
            indexByMessageID[message.id] = indexOffset + _messages.count - 1
        }

        return InsertResult(inserted: true, trimmedMessageIDs: [])
    }

    /// Replace-or-append by message ID. An existing message keeps its
    /// timeline position (in-place updates like media progress reuse the
    /// original timestamp); a new message goes through ordered insertion.
    fileprivate func upsert(_ message: BitchatMessage) -> UpsertOutcome {
        if let index = physicalIndex(forMessageID: message.id) {
            _timelineRevision &+= 1
            messages[index] = message
            return .updated
        }
        let result = insert(message)
        return .appended(trimmedMessageIDs: result.trimmedMessageIDs)
    }

    /// Rewrites `senderPeerID` from `sourcePeerID` to `destinationPeerID` in
    /// one pass (single observation mutation) during alias consolidation.
    /// Returns the ID of the last rewritten message, or `nil` if none matched.
    fileprivate func rewriteSenderPeerID(from sourcePeerID: PeerID, to destinationPeerID: PeerID) -> String? {
        guard sourcePeerID != destinationPeerID else { return nil }
        var rewrittenIndices: [Int] = []
        for idx in _messages.indices where _messages[idx].senderPeerID == sourcePeerID {
            rewrittenIndices.append(idx)
        }
        guard !rewrittenIndices.isEmpty else { return nil }
        var updated = _messages
        var lastID: String?
        for idx in rewrittenIndices {
            let rewritten = updated[idx].withSenderPeerID(destinationPeerID)
            updated[idx] = rewritten
            lastID = rewritten.id
        }
        _timelineRevision &+= 1
        messages = updated
        return lastID
    }

    /// Applies a delivery status keyed by message ID, honoring the
    /// no-downgrade rule (the SOLE enforcement point — every delivery
    /// update flows through the store): equal statuses are skipped, and
    /// `.read` is never downgraded to `.delivered` or `.sent`.
    /// Returns `true` when the status was applied.
    fileprivate func applyDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) -> Bool {
        guard let index = physicalIndex(forMessageID: messageID) else { return false }
        guard !Self.shouldSkipStatusUpdate(current: _messages[index].deliveryStatus, new: status) else { return false }

        _timelineRevision &+= 1
        messages[index].deliveryStatus = status
        return true
    }

    /// Returns whichever of `lhs` / `rhs` appears earlier in `messages`,
    /// ignoring any ID not present in this conversation.
    fileprivate func earlierMessageID(_ lhs: String?, _ rhs: String?) -> String? {
        let lhsIdx = lhs.flatMap { physicalIndex(forMessageID: $0) }
        let rhsIdx = rhs.flatMap { physicalIndex(forMessageID: $0) }
        switch (lhsIdx, rhsIdx) {
        case let (l?, r?):
            return l <= r ? lhs : rhs
        case (_?, nil):
            return lhs
        case (nil, _?):
            return rhs
        case (nil, nil):
            return nil
        }
    }

    @discardableResult
    fileprivate func setUnread(_ unread: Bool, firstUnreadMessageID candidateID: String? = nil) -> Bool {
        if !unread {
            guard _isUnread || _firstUnreadMessageID != nil else { return false }
            if _isUnread {
                isUnread = false
            }
            if _firstUnreadMessageID != nil {
                firstUnreadMessageID = nil
            }
            return true
        }
        let wasUnread = _isUnread
        if !wasUnread {
            isUnread = true
        }
        let resolvedAnchor = earlierMessageID(_firstUnreadMessageID, candidateID)
        if _firstUnreadMessageID != resolvedAnchor {
            firstUnreadMessageID = resolvedAnchor
        }
        return !wasUnread
    }

    /// Removes a single message by ID. Returns the removed message, or
    /// `nil` when no message with that ID exists.
    fileprivate func remove(messageID: String) -> BitchatMessage? {
        guard let index = physicalIndex(forMessageID: messageID) else { return nil }
        _timelineRevision &+= 1
        let removed = messages.remove(at: index)
        indexByMessageID.removeValue(forKey: messageID)
        if index == 0 {
            indexOffset += 1
        } else {
            reindex(from: index)
        }
        if _firstUnreadMessageID == messageID {
            firstUnreadMessageID = (_isUnread && index < _messages.count) ? _messages[index].id : nil
        }
        return removed
    }

    fileprivate func messageID(immediatelyAfter messageID: String) -> String? {
        guard let index = physicalIndex(forMessageID: messageID) else { return nil }
        let nextIndex = index + 1
        return nextIndex < _messages.count ? _messages[nextIndex].id : nil
    }

    /// Removes every message matching `predicate`. Returns the removed
    /// message IDs (empty when nothing matched) and, when `trackedMessageID`
    /// is supplied, the first surviving message ID at or after its prior
    /// position (`nil` if no message at or after it survived).
    fileprivate func removeAll(
        trackingNextAfter trackedMessageID: String? = nil,
        where predicate: (BitchatMessage) -> Bool
    ) -> (removedIDs: [String], nextSurvivingTrackedID: String?) {
        let previousAnchorIndex = _firstUnreadMessageID.flatMap { physicalIndex(forMessageID: $0) }
        let trackedIndex = trackedMessageID.flatMap { physicalIndex(forMessageID: $0) }
        var nextSurvivingAnchorID: String?
        var nextSurvivingTrackedID: String?
        var removedIDs: [String] = []
        var kept: [BitchatMessage] = []
        kept.reserveCapacity(_messages.count)
        for (idx, message) in _messages.enumerated() {
            if predicate(message) {
                removedIDs.append(message.id)
            } else {
                if let previousAnchorIndex, nextSurvivingAnchorID == nil, idx >= previousAnchorIndex {
                    nextSurvivingAnchorID = message.id
                }
                if let trackedIndex, nextSurvivingTrackedID == nil, idx >= trackedIndex {
                    nextSurvivingTrackedID = message.id
                }
                kept.append(message)
            }
        }
        guard !removedIDs.isEmpty else {
            return ([], trackedIndex != nil ? trackedMessageID : nil)
        }
        _timelineRevision &+= 1
        messages = kept
        for id in removedIDs {
            indexByMessageID.removeValue(forKey: id)
        }
        indexOffset = 0
        reindex(from: 0)
        if let anchor = _firstUnreadMessageID, !containsMessage(withID: anchor) {
            firstUnreadMessageID = _isUnread ? nextSurvivingAnchorID : nil
        }
        return (removedIDs, nextSurvivingTrackedID)
    }

    fileprivate func clearMessages() {
        _timelineRevision &+= 1
        messages.removeAll()
        indexByMessageID.removeAll()
        indexOffset = 0
        if _firstUnreadMessageID != nil {
            firstUnreadMessageID = nil
        }
    }

    // MARK: Diagnostics

    /// Appends human-readable invariant violations for this conversation
    /// (empty when healthy): the ID index must be the exact inverse of the
    /// messages array, the cap must hold, and timestamps must be
    /// non-decreasing (equal timestamps keep arrival order, so only strict
    /// inversions are violations). O(messages); allocates only on violation.
    fileprivate func collectInvariantViolations(into violations: inout [String], label: String) {
        if indexByMessageID.count != _messages.count {
            violations.append("\(label): index has \(indexByMessageID.count) entries for \(_messages.count) messages")
        }
        if _messages.count > cap {
            violations.append("\(label): \(_messages.count) messages exceeds cap \(cap)")
        }
        var previousTimestamp: Date?
        for position in _messages.indices {
            let message = _messages[position]
            // Count equality + every message resolving to its own position
            // proves the index is exactly the inverse map (no stale extras).
            if let logicalIndex = indexByMessageID[message.id] {
                let expectedIndex = indexOffset + position
                if logicalIndex != expectedIndex {
                    violations.append("\(label): message \(message.id.prefix(8))… at \(position) indexed at \(logicalIndex - indexOffset)")
                }
            } else {
                violations.append("\(label): message \(message.id.prefix(8))… at \(position) missing from index")
            }
            if let previousTimestamp, message.timestamp < previousTimestamp {
                violations.append("\(label): timestamp order violated at \(position)")
            }
            previousTimestamp = message.timestamp
        }
        if let anchorID = _firstUnreadMessageID {
            if !_isUnread {
                violations.append("\(label): firstUnreadMessageID set while conversation is read")
            }
            if !containsMessage(withID: anchorID) {
                violations.append("\(label): firstUnreadMessageID \(anchorID.prefix(8))… missing from messages")
            }
        }
    }

    // MARK: Internals

    static func shouldSkipStatusUpdate(current: DeliveryStatus, new: DeliveryStatus) -> Bool {
        if current == new { return true }

        // Never downgrade to a weaker delivery state. Ordering of certainty:
        // sending < carried < sent < delivered < read. A physical courier
        // handoff (`.carried`) is an offline best-effort fallback, so once a
        // live transport or Nostr relay accepts the message (`.sent`), `.sent`
        // supersedes `.carried` and a late courier callback must not downgrade
        // `.sent` back to `.carried`. A late asynchronous failure is weaker
        // than a confirmed recipient receipt too, so it may not replace
        // `.delivered`/`.read`. Same for the `.sending` stamp a pre-handshake
        // resend emits asynchronously: it can land after the message already
        // reached `.carried`/`.sent`, and those were already truthful.
        // (`.failed` → `.sending` stays allowed so a real failure retry is visible.)
        switch (current, new) {
        case (.read, .delivered), (.read, .sent), (.read, .carried), (.read, .sending), (.read, .failed):
            return true
        case (.delivered, .sent), (.delivered, .carried), (.delivered, .sending), (.delivered, .failed):
            return true
        case (.sent, .carried), (.sent, .sending):
            return true
        case (.carried, .sending):
            return true
        case (_, .notSentYet):
            // .notSentYet is the pre-transport initial state; once a message
            // has any real status, resetting to it is always a downgrade.
            return true
        default:
            return false
        }
    }

    /// Upper-bound binary search: first index whose timestamp is strictly
    /// greater than `timestamp`, so equal-timestamp messages keep arrival
    /// order.
    private static func insertionIndex(for timestamp: Date, in messages: [BitchatMessage]) -> Int {
        var low = 0
        var high = messages.count
        while low < high {
            let mid = (low + high) / 2
            if messages[mid].timestamp <= timestamp {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func reindex(from start: Int) {
        for index in start..<_messages.count {
            indexByMessageID[_messages[index].id] = indexOffset + index
        }
    }

    private func physicalIndex(forMessageID messageID: String) -> Int? {
        guard let logicalIndex = indexByMessageID[messageID] else { return nil }
        let index = logicalIndex - indexOffset
        guard _messages.indices.contains(index) else { return nil }
        return index
    }
}

// MARK: - ConversationChange

/// Typed mutation events for non-UI consumers (delivery tracking,
/// notifications, sync) that need "something changed in conversation X"
/// without subscribing to whole message arrays. Emitted on the store's
/// `changes` subject AFTER the corresponding state is consistent.
enum ConversationChange {
    case appended(ConversationID, BitchatMessage)
    case updated(ConversationID, messageID: String)
    case statusChanged(ConversationID, messageID: String, DeliveryStatus)
    case messageRemoved(ConversationID, messageID: String)
    case cleared(ConversationID)
    case removed(ConversationID)
    case migrated(from: ConversationID, to: ConversationID)
    case unreadChanged(ConversationID, isUnread: Bool)
}

// MARK: - ConversationStore

/// Sole writer and sole holder of conversation message state. All mutations
/// go through the intent API below; backing collections are `private(set)`.
/// Reads are synchronous — writers and readers share the main actor, so
/// after an intent returns every observer sees the result.
@MainActor
@Observable
final class ConversationStore {
    /// Transient unread boundary snapshotted when opening an unread direct
    /// conversation (before `markRead` clears the inbox badge), so the message
    /// list can render an "Unread" divider and scroll straight to the first
    /// unread message. Cleared when leaving the chat or sending a reply.
    struct SessionUnreadAnchor: Equatable {
        let conversationID: ConversationID
        let firstUnreadMessageID: String
    }

    /// Conversation creation order; observed so list-style consumers can
    /// observe conversations appearing/disappearing without rebuilding from
    /// the dictionary.
    private(set) var conversationIDs: [ConversationID] = []
    private(set) var selectedConversationID: ConversationID?
    private(set) var unreadConversations: Set<ConversationID> = []
    private(set) var activeSessionUnreadAnchor: SessionUnreadAnchor?
    /// Monotonic token bumped when an open private timeline needs to re-land
    /// (notification tap targeting an already-open DM, or async encrypted
    /// history finishing restoration behind an already-mounted chat sheet).
    private(set) var privateLandingRequestToken: UInt64 = 0

    // MARK: Selection state
    // The two UI selection axes: which public channel is active, and which
    // private chat (if any) is open on top of it. `selectedConversationID`
    // is derived: the open private chat wins, otherwise the active public
    // channel's conversation. Mutate via `setActiveChannel` /
    // `setSelectedPrivatePeer` only.

    private(set) var activeChannel: ChannelID = .mesh
    private(set) var selectedPrivatePeerID: PeerID?

    @ObservationIgnored private(set) var conversationsByID: [ConversationID: Conversation] = [:]

    /// Store-level message-ID → conversation-membership map for ID-only
    /// lookups (delivery receipts arrive with a message ID, not a
    /// conversation). Maintained incrementally at every mutation point —
    /// all mutation is centralized in the intent API below, so the map is
    /// exact, never scanned or rebuilt.
    ///
    /// The value is a `Set` because a private message can legitimately live
    /// in TWO direct conversations: a partial peer-ID migration copies it
    /// and keeps the original chat. A delivery update must reach both
    /// copies.
    @ObservationIgnored private var conversationIDsByMessageID: [String: Set<ConversationID>] = [:]

    /// Monotonic count of messages inserted into any conversation (appends,
    /// upsert-appends, migration inserts). Field-observability only: the
    /// periodic store audit folds the delta into its heartbeat line so logs
    /// carry throughput context. Never read on a hot path.
    @ObservationIgnored private(set) var appendCount: Int = 0

    @ObservationIgnored let changes = PassthroughSubject<ConversationChange, Never>()

    // MARK: Intent API

    /// True when a conversation already exists in the store (does not create one).
    func hasConversation(for id: ConversationID) -> Bool {
        conversationsByID[id] != nil
    }

    /// Returns the conversation for `id`, creating it (with the cap policy
    /// for its kind) on first access.
    @discardableResult
    func conversation(for id: ConversationID) -> Conversation {
        if let existing = conversationsByID[id] {
            return existing
        }
        let conversation = Conversation(id: id, cap: Self.cap(for: id))
        conversationsByID[id] = conversation
        conversationIDs.append(id)
        return conversation
    }

    /// Appends a message in timestamp order. Returns `false` (and emits
    /// nothing) if a message with the same ID is already present.
    @discardableResult
    func append(_ message: BitchatMessage, to id: ConversationID) -> Bool {
        let conversation = conversation(for: id)
        let result = conversation.insert(message)
        guard result.inserted else { return false }
        registerMessageID(message.id, in: id)
        unregisterMessageIDs(result.trimmedMessageIDs, from: id)
        if !result.trimmedMessageIDs.isEmpty {
            reconcileSessionUnreadAnchor(in: id, fallbackMessageID: conversation.messages.first?.id)
        }
        changes.send(.appended(id, message))
        return true
    }

    /// Appends a batch of messages to one conversation with a single
    /// tracked `messages` array write and a single cap trim. Returns the
    /// messages actually inserted (excluding ID duplicates).
    @discardableResult
    func appendBatch(_ messages: [BitchatMessage], to id: ConversationID) -> [BitchatMessage] {
        guard !messages.isEmpty else { return [] }
        if messages.count == 1 {
            return append(messages[0], to: id) ? messages : []
        }
        let conversation = conversation(for: id)
        let result = conversation.insertBatch(messages)
        guard !result.inserted.isEmpty else { return [] }
        for message in result.inserted {
            registerMessageID(message.id, in: id)
        }
        unregisterMessageIDs(result.trimmedMessageIDs, from: id)
        if !result.trimmedMessageIDs.isEmpty {
            reconcileSessionUnreadAnchor(in: id, fallbackMessageID: conversation.messages.first?.id)
        }
        for message in result.inserted {
            changes.send(.appended(id, message))
        }
        return result.inserted
    }

    /// Replace-or-append by message ID (media progress, edits).
    func upsertByID(_ message: BitchatMessage, in id: ConversationID) {
        let conversation = conversation(for: id)
        switch conversation.upsert(message) {
        case .appended(let trimmedMessageIDs):
            registerMessageID(message.id, in: id)
            unregisterMessageIDs(trimmedMessageIDs, from: id)
            if !trimmedMessageIDs.isEmpty {
                reconcileSessionUnreadAnchor(in: id, fallbackMessageID: conversation.messages.first?.id)
            }
            changes.send(.appended(id, message))
        case .updated:
            changes.send(.updated(id, messageID: message.id))
        }
    }

    /// Rewrites every message in `id` whose `senderPeerID == sourcePeerID` to
    /// `destinationPeerID` in a single array mutation and single change event.
    func rewriteSenderPeerID(from sourcePeerID: PeerID, to destinationPeerID: PeerID, in id: ConversationID) {
        guard let conversation = conversationsByID[id],
              let lastRewrittenID = conversation.rewriteSenderPeerID(from: sourcePeerID, to: destinationPeerID) else {
            return
        }
        changes.send(.updated(id, messageID: lastRewrittenID))
    }

    /// Applies a delivery status keyed by message ID. Returns `false` when
    /// the message is unknown or the update would downgrade the status
    /// (read beats delivered beats sent).
    @discardableResult
    func setDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, in id: ConversationID) -> Bool {
        guard let conversation = conversationsByID[id],
              conversation.applyDeliveryStatus(status, forMessageID: messageID) else {
            return false
        }
        changes.send(.statusChanged(id, messageID: messageID, status))
        return true
    }

    /// Applies a delivery status to EVERY conversation containing
    /// `messageID` (ID-only — delivery receipts don't know conversations;
    /// mirrored private copies live in two direct chats). Returns `false`
    /// when the message is unknown or no copy changed (equal status or
    /// downgrade — read beats delivered beats sent).
    @discardableResult
    func setDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) -> Bool {
        guard let ids = conversationIDsByMessageID[messageID] else { return false }
        return applyDeliveryStatus(status, forMessageID: messageID, among: ids)
    }

    /// Applies an authenticated delivery/read receipt only to the supplied
    /// direct-conversation aliases. A colliding message ID in another peer's
    /// conversation (or a public timeline) must not inherit the receipt.
    @discardableResult
    func setDeliveryStatus(
        _ status: DeliveryStatus,
        forMessageID messageID: String,
        inDirectPeerAliases peerIDs: Set<PeerID>
    ) -> Bool {
        guard !peerIDs.isEmpty,
              let indexedIDs = conversationIDsByMessageID[messageID] else {
            return false
        }
        let allowedIDs = Set(peerIDs.map { ConversationID.directPeer($0) })
        return applyDeliveryStatus(
            status,
            forMessageID: messageID,
            among: indexedIDs.intersection(allowedIDs)
        )
    }

    private func applyDeliveryStatus(
        _ status: DeliveryStatus,
        forMessageID messageID: String,
        among ids: Set<ConversationID>
    ) -> Bool {
        guard !ids.isEmpty else { return false }
        var applied = false
        for id in ids {
            if setDeliveryStatus(status, forMessageID: messageID, in: id) {
                applied = true
            }
        }
        return applied
    }

    /// Current delivery status of `messageID` in whichever conversation
    /// holds it (mirrored copies share status — see `setDeliveryStatus`).
    func deliveryStatus(forMessageID messageID: String) -> DeliveryStatus? {
        guard let ids = conversationIDsByMessageID[messageID] else { return nil }
        for id in ids {
            if let status = conversationsByID[id]?.message(withID: messageID)?.deliveryStatus {
                return status
            }
        }
        return nil
    }

    /// Every conversation currently containing `messageID` (empty when the
    /// message is unknown).
    func conversationIDs(forMessageID messageID: String) -> Set<ConversationID> {
        conversationIDsByMessageID[messageID] ?? []
    }

    func markRead(_ id: ConversationID) {
        if let anchorID = conversationsByID[id]?.firstUnreadMessageID,
           let selectedPeerID = selectedPrivatePeerID,
           id == .directPeer(selectedPeerID) {
            mergeSessionUnreadAnchor(anchorID, for: id)
        }
        let wasUnread = unreadConversations.contains(id)
        if wasUnread {
            unreadConversations.remove(id)
        }
        conversationsByID[id]?.setUnread(false)
        guard wasUnread else { return }
        changes.send(.unreadChanged(id, isUnread: false))
    }

    func markUnread(_ id: ConversationID, firstUnreadMessageID: String? = nil) {
        let conversation = conversation(for: id)
        let becameUnread = !unreadConversations.contains(id)
        if becameUnread {
            unreadConversations.insert(id)
            if firstUnreadMessageID != nil,
               activeSessionUnreadAnchor?.conversationID == id {
                activeSessionUnreadAnchor = nil
            }
        }
        conversation.setUnread(true, firstUnreadMessageID: firstUnreadMessageID)
        guard becameUnread else { return }
        changes.send(.unreadChanged(id, isUnread: true))
    }

    /// Records or refines the active session's unread anchor for the currently
    /// selected direct conversation, preserving whichever message appears
    /// earlier in the timeline (e.g., when async history restore reveals older
    /// unread messages before a push-handoff message).
    func recordSessionUnreadAnchor(_ messageID: String, for id: ConversationID) {
        mergeSessionUnreadAnchor(messageID, for: id)
    }

    /// Clears the active session's unread anchor (when leaving the chat,
    /// sending a reply, or clearing the conversation).
    func clearSessionUnreadAnchor(for id: ConversationID? = nil) {
        guard let current = activeSessionUnreadAnchor else { return }
        if id == nil || current.conversationID == id {
            activeSessionUnreadAnchor = nil
        }
    }

    /// Signals the mounted private message list to re-land on its unread
    /// boundary (or bottom if all read), even if `selectedPrivatePeerID` did
    /// not change.
    func requestPrivateLanding() {
        privateLandingRequestToken &+= 1
    }

    /// Selects a conversation (creating it if needed) or clears the
    /// selection with `nil`.
    func select(_ id: ConversationID?) {
        if let id {
            conversation(for: id)
        }
        guard selectedConversationID != id else { return }
        selectedConversationID = id
    }

    /// Switches the active public channel. While no private chat is open
    /// the selection follows the channel.
    func setActiveChannel(_ channelID: ChannelID) {
        if activeChannel != channelID {
            activeChannel = channelID
        }
        refreshDerivedSelection()
    }

    /// Opens a private chat (`nil` closes it, returning the selection to the
    /// active public channel's conversation).
    func setSelectedPrivatePeer(_ peerID: PeerID?) {
        let previousPeer = _selectedPrivatePeerID
        if previousPeer != peerID {
            if _activeSessionUnreadAnchor != nil {
                activeSessionUnreadAnchor = nil
            }
            selectedPrivatePeerID = peerID
        }
        if let peerID {
            let convID = ConversationID.directPeer(peerID)
            if let anchorID = conversationsByID[convID]?.firstUnreadMessageID {
                mergeSessionUnreadAnchor(anchorID, for: convID)
            }
        } else if _activeSessionUnreadAnchor != nil {
            activeSessionUnreadAnchor = nil
        }
        refreshDerivedSelection()
    }

    private func mergeSessionUnreadAnchor(_ candidateID: String, for id: ConversationID) {
        guard let selectedPeerID = selectedPrivatePeerID,
              id == .directPeer(selectedPeerID),
              let conversation = conversationsByID[id],
              conversation.containsMessage(withID: candidateID) else {
            return
        }
        let mergedID: String?
        if let existing = activeSessionUnreadAnchor, existing.conversationID == id {
            mergedID = conversation.earlierMessageID(existing.firstUnreadMessageID, candidateID)
        } else {
            mergedID = candidateID
        }
        let next = mergedID.map { SessionUnreadAnchor(conversationID: id, firstUnreadMessageID: $0) }
        if activeSessionUnreadAnchor != next {
            activeSessionUnreadAnchor = next
        }
    }

    private func reconcileSessionUnreadAnchor(
        in id: ConversationID,
        fallbackMessageID: String?
    ) {
        guard let current = activeSessionUnreadAnchor, current.conversationID == id else { return }
        guard let conversation = conversationsByID[id] else {
            activeSessionUnreadAnchor = nil
            return
        }
        guard !conversation.containsMessage(withID: current.firstUnreadMessageID) else { return }
        if let fallbackMessageID, conversation.containsMessage(withID: fallbackMessageID) {
            activeSessionUnreadAnchor = SessionUnreadAnchor(
                conversationID: id,
                firstUnreadMessageID: fallbackMessageID
            )
        } else {
            activeSessionUnreadAnchor = nil
        }
    }

    private func refreshDerivedSelection() {
        if let peerID = selectedPrivatePeerID {
            select(.directPeer(peerID))
        } else {
            select(ConversationID(channelID: activeChannel))
        }
    }

    /// Moves all messages from `source` into `destination` (the
    /// ephemeral↔stable peer-ID handoff): dedups by message ID, preserves
    /// timestamp order, carries unread state over, and hands off the
    /// selection — mirroring `ChatPrivateConversationCoordinator`'s
    /// migration semantics. The source conversation is removed. Emits a
    /// single `.migrated(from:to:)` once the whole move is consistent.
    func migrateConversation(from source: ConversationID, to destination: ConversationID) {
        guard source != destination, let sourceConversation = conversationsByID[source] else { return }

        let destinationConversation = conversation(for: destination)
        let sourceMessages = sourceConversation.messages
        let batchResult = destinationConversation.insertBatch(sourceMessages)
        for message in batchResult.inserted {
            registerMessageID(message.id, in: destination)
        }
        // Preserve any higher delivery status (e.g. `.delivered`/`.read`) from
        // source copies whose IDs already existed in destination with a weaker
        // status (e.g. `.sent`), respecting `Conversation`'s no-downgrade rule.
        if batchResult.inserted.count < sourceMessages.count {
            let insertedIDs = Set(batchResult.inserted.map(\.id))
            for message in sourceMessages where !insertedIDs.contains(message.id) {
                _ = destinationConversation.applyDeliveryStatus(message.deliveryStatus, forMessageID: message.id)
            }
        }
        unregisterMessageIDs(batchResult.trimmedMessageIDs, from: destination)
        for messageID in sourceConversation.messageIDs {
            unregisterMessageID(messageID, from: source)
        }

        let sourceFirstUnreadID = sourceConversation.firstUnreadMessageID
        let destFirstUnreadID = destinationConversation.firstUnreadMessageID
        let sourceSessionAnchorID = (activeSessionUnreadAnchor?.conversationID == source)
            ? activeSessionUnreadAnchor?.firstUnreadMessageID
            : nil
        let destSessionAnchorID = (activeSessionUnreadAnchor?.conversationID == destination)
            ? activeSessionUnreadAnchor?.firstUnreadMessageID
            : nil

        let wasUnread = _unreadConversations.contains(source)
        let destWasUnread = _unreadConversations.contains(destination)
        let wasSelected = _selectedConversationID == source

        conversationsByID.removeValue(forKey: source)
        sourceConversation.clearMessages()
        sourceConversation.setUnread(false)
        conversationIDs.removeAll { $0 == source }
        if wasUnread {
            unreadConversations.remove(source)
        }

        if wasUnread || destWasUnread {
            if !destWasUnread {
                unreadConversations.insert(destination)
            }
            let mergedUnreadID = destinationConversation.earlierMessageID(sourceFirstUnreadID, destFirstUnreadID)
            destinationConversation.setUnread(true, firstUnreadMessageID: mergedUnreadID)
        }
        if wasSelected {
            selectedConversationID = destination
            // Keep the private-peer selection axis consistent with the
            // handed-off selection.
            if let peerID = selectedPrivatePeerID,
               source == .directPeer(peerID),
               case .direct(let destinationHandle) = destination {
                selectedPrivatePeerID = destinationHandle.routingPeerID
            }
        }
        if sourceSessionAnchorID != nil || destSessionAnchorID != nil {
            if let mergedSessionID = destinationConversation.earlierMessageID(sourceSessionAnchorID, destSessionAnchorID) {
                activeSessionUnreadAnchor = SessionUnreadAnchor(
                    conversationID: destination,
                    firstUnreadMessageID: mergedSessionID
                )
            } else if activeSessionUnreadAnchor?.conversationID == source {
                activeSessionUnreadAnchor = nil
            }
        }

        changes.send(.migrated(from: source, to: destination))
    }

    /// Removes a single message by ID from a conversation. Returns the
    /// removed message, or `nil` (emitting nothing) when the conversation or
    /// message is unknown.
    @discardableResult
    func removeMessage(withID messageID: String, from id: ConversationID) -> BitchatMessage? {
        guard let conversation = conversationsByID[id] else { return nil }
        let nextAfterAnchor = (activeSessionUnreadAnchor?.conversationID == id && activeSessionUnreadAnchor?.firstUnreadMessageID == messageID)
            ? conversation.messageID(immediatelyAfter: messageID)
            : nil
        guard let removed = conversation.remove(messageID: messageID) else {
            return nil
        }
        unregisterMessageID(messageID, from: id)
        reconcileSessionUnreadAnchor(in: id, fallbackMessageID: nextAfterAnchor)
        changes.send(.messageRemoved(id, messageID: messageID))
        return removed
    }

    /// Removes every message matching `predicate` from a conversation,
    /// emitting one `.messageRemoved` per removed message after the
    /// conversation is consistent. No-op for unknown conversations.
    func removeMessages(from id: ConversationID, where predicate: (BitchatMessage) -> Bool) {
        guard let conversation = conversationsByID[id] else { return }
        let trackedAnchorID = (activeSessionUnreadAnchor?.conversationID == id)
            ? activeSessionUnreadAnchor?.firstUnreadMessageID
            : nil
        let removal = conversation.removeAll(trackingNextAfter: trackedAnchorID, where: predicate)
        unregisterMessageIDs(removal.removedIDs, from: id)
        reconcileSessionUnreadAnchor(in: id, fallbackMessageID: removal.nextSurvivingTrackedID)
        for messageID in removal.removedIDs {
            changes.send(.messageRemoved(id, messageID: messageID))
        }
    }

    /// Empties a conversation's timeline but keeps the conversation (and
    /// its unread/selection state) alive.
    func clear(_ id: ConversationID) {
        guard let conversation = conversationsByID[id] else { return }
        for messageID in conversation.messageIDs {
            unregisterMessageID(messageID, from: id)
        }
        conversation.clearMessages()
        clearSessionUnreadAnchor(for: id)
        changes.send(.cleared(id))
    }

    /// Removes a conversation entirely, including unread state; clears the
    /// selection if it pointed at the removed conversation.
    func removeConversation(_ id: ConversationID) {
        guard let conversation = conversationsByID.removeValue(forKey: id) else { return }
        for messageID in conversation.messageIDs {
            unregisterMessageID(messageID, from: id)
        }
        conversation.clearMessages()
        conversation.setUnread(false)
        conversationIDs.removeAll { $0 == id }
        if _unreadConversations.contains(id) {
            unreadConversations.remove(id)
        }
        clearSessionUnreadAnchor(for: id)
        if _selectedConversationID == id {
            selectedConversationID = nil
        }
        changes.send(.removed(id))
    }

    func clearAll() {
        let removedIDs = _conversationIDs
        guard !removedIDs.isEmpty || _selectedConversationID != nil || _selectedPrivatePeerID != nil else { return }

        let removedConversations = Array(conversationsByID.values)
        conversationsByID.removeAll()
        for conversation in removedConversations {
            conversation.clearMessages()
            conversation.setUnread(false)
        }
        if !_conversationIDs.isEmpty {
            conversationIDs.removeAll()
        }
        if !_unreadConversations.isEmpty {
            unreadConversations.removeAll()
        }
        conversationIDsByMessageID.removeAll()
        if _activeSessionUnreadAnchor != nil {
            activeSessionUnreadAnchor = nil
        }
        if _selectedConversationID != nil {
            selectedConversationID = nil
        }
        if _selectedPrivatePeerID != nil {
            selectedPrivatePeerID = nil
        }

        for id in removedIDs {
            changes.send(.removed(id))
        }
    }

    /// O(1) lookup of a message by ID across all conversations using the
    /// store-level message-ID index.
    func message(withID messageID: String) -> BitchatMessage? {
        guard let ids = conversationIDsByMessageID[messageID] else { return nil }
        for convID in ids {
            if let message = conversationsByID[convID]?.message(withID: messageID) {
                return message
            }
        }
        return nil
    }

    /// O(1) lookup of the first direct routing `PeerID` holding `messageID`.
    func directPeerID(forMessageID messageID: String) -> PeerID? {
        guard let ids = conversationIDsByMessageID[messageID] else { return nil }
        for convID in ids {
            if case .direct(let handle) = convID {
                return handle.routingPeerID
            }
        }
        return nil
    }

    // MARK: Diagnostics

    /// Total messages across all conversations. O(#conversations) — heartbeat
    /// logging only, never a hot path.
    var totalMessageCount: Int {
        conversationsByID.values.reduce(0) { $0 + $1.messages.count }
    }

    /// Number of distinct message IDs in the store-level membership map.
    var messageIDMapCount: Int {
        conversationIDsByMessageID.count
    }

    /// Verifies the store's correctness invariants and returns human-readable
    /// violations (empty = healthy). Intended for a periodic field audit:
    /// O(total messages) and allocation-free while healthy. Checks:
    /// - the `conversationIDs` ordering array matches `conversationsByID`
    /// - per conversation: ID index exact, cap held, timestamp order
    ///   (see `Conversation.collectInvariantViolations`)
    /// - the message-ID → conversation map matches reality exactly: every
    ///   mapped membership points at a live conversation actually holding
    ///   the message, and total memberships equal total messages (with the
    ///   forward check, equality proves no conversation message is missing
    ///   from the map)
    /// - `unreadConversations` only references existing conversations
    /// - `selectedConversationID`, when set, references an existing
    ///   conversation (`select(_:)` creates on selection and
    ///   `removeConversation`/`clearAll` clear it, so existence is the
    ///   invariant for both the channel-derived and direct-peer cases)
    func auditInvariants() -> [String] {
        var violations: [String] = []

        if _conversationIDs.count != conversationsByID.count {
            violations.append("conversationIDs lists \(_conversationIDs.count) conversations but dictionary holds \(conversationsByID.count)")
        }
        for id in _conversationIDs where conversationsByID[id] == nil {
            violations.append("conversationIDs lists \(id.auditDescription) but no conversation exists")
        }

        var totalMessages = 0
        for (id, conversation) in conversationsByID {
            totalMessages += conversation.messages.count
            conversation.collectInvariantViolations(into: &violations, label: id.auditDescription)
        }

        var totalMappedMemberships = 0
        for (messageID, ids) in conversationIDsByMessageID {
            totalMappedMemberships += ids.count
            if ids.isEmpty {
                violations.append("message map: \(messageID.prefix(8))… has an empty membership set")
            }
            for id in ids {
                guard let conversation = conversationsByID[id] else {
                    violations.append("message map: \(messageID.prefix(8))… claims unknown conversation \(id.auditDescription)")
                    continue
                }
                if !conversation.containsMessage(withID: messageID) {
                    violations.append("message map: \(messageID.prefix(8))… not present in claimed conversation \(id.auditDescription)")
                }
            }
        }
        if totalMappedMemberships != totalMessages {
            violations.append("message map holds \(totalMappedMemberships) memberships but conversations hold \(totalMessages) messages")
        }

        for id in _unreadConversations where conversationsByID[id] == nil {
            violations.append("unreadConversations contains unknown conversation \(id.auditDescription)")
        }

        if let selected = _selectedConversationID, conversationsByID[selected] == nil {
            violations.append("selectedConversationID \(selected.auditDescription) has no conversation")
        }

        if let sessionAnchor = _activeSessionUnreadAnchor {
            if _selectedPrivatePeerID.map(ConversationID.directPeer) != sessionAnchor.conversationID {
                violations.append("activeSessionUnreadAnchor targets \(sessionAnchor.conversationID.auditDescription) outside selectedPrivatePeerID")
            }
            if conversationsByID[sessionAnchor.conversationID]?.containsMessage(withID: sessionAnchor.firstUnreadMessageID) != true {
                violations.append("activeSessionUnreadAnchor \(sessionAnchor.firstUnreadMessageID.prefix(8))… missing from \(sessionAnchor.conversationID.auditDescription)")
            }
        }

        return violations
    }

    // MARK: Internals

    private func registerMessageID(_ messageID: String, in id: ConversationID) {
        conversationIDsByMessageID[messageID, default: []].insert(id)
        // Single choke point for every successful insertion (append, upsert
        // append, migration insert) — the audit heartbeat's throughput delta.
        appendCount += 1
    }

    private func unregisterMessageID(_ messageID: String, from id: ConversationID) {
        guard var ids = conversationIDsByMessageID[messageID] else { return }
        ids.remove(id)
        if ids.isEmpty {
            conversationIDsByMessageID.removeValue(forKey: messageID)
        } else {
            conversationIDsByMessageID[messageID] = ids
        }
    }

    private func unregisterMessageIDs(_ messageIDs: [String], from id: ConversationID) {
        for messageID in messageIDs {
            unregisterMessageID(messageID, from: id)
        }
    }

    private static func cap(for id: ConversationID) -> Int {
        switch id {
        case .mesh:
            return TransportConfig.meshTimelineCap
        case .geohash:
            return TransportConfig.geoTimelineCap
        case .direct:
            return TransportConfig.privateChatCap
        }
    }
}

// MARK: - Direct-conversation keying + derived views

extension ConversationID {
    /// Direct-conversation ID keyed by the *raw* routing peer ID.
    ///
    /// Direct conversations are deliberately keyed per `PeerID`, not per
    /// resolved identity: the private-chat coordinators consolidate/migrate
    /// between a peer's ephemeral and stable IDs explicitly, so a raw lookup
    /// by whichever peer ID is selected finds the right timeline without an
    /// identity-resolution layer.
    static func directPeer(_ peerID: PeerID) -> ConversationID {
        .direct(PeerHandle(id: "peer:\(peerID.id)", routingPeerID: peerID))
    }
}

extension ConversationStore {
    /// All direct conversations' messages keyed by routing peer ID — the
    /// shape `ChatViewModel.privateChats` exposes to the coordinators.
    /// Values are the conversations' backing arrays (COW), so building this
    /// is O(#conversations), not O(#messages).
    func directMessagesByRoutingPeerID() -> [PeerID: [BitchatMessage]] {
        var messagesByPeerID: [PeerID: [BitchatMessage]] = [:]
        messagesByPeerID.reserveCapacity(conversationsByID.count)
        for (id, conversation) in conversationsByID {
            guard case .direct(let handle) = id else { continue }
            messagesByPeerID[handle.routingPeerID] = conversation.messages
        }
        return messagesByPeerID
    }

    /// Unread direct conversations as routing peer IDs — the shape
    /// `ChatViewModel.unreadPrivateMessages` exposes to the coordinators.
    func unreadDirectRoutingPeerIDs() -> Set<PeerID> {
        var peerIDs = Set<PeerID>()
        for id in unreadConversations {
            guard case .direct(let handle) = id else { continue }
            peerIDs.insert(handle.routingPeerID)
        }
        return peerIDs
    }

    /// True when at least one direct conversation is marked unread.
    var hasUnreadDirectConversations: Bool {
        unreadConversations.contains { id in
            if case .direct = id { return true }
            return false
        }
    }

    /// Message IDs across the direct mesh and Noise-key conversations: the
    /// threads that use the plain read-receipt records. Pruning keeps a plain
    /// record only while one of these threads holds its message; `nostr_`
    /// threads keep their own records (`ScopedReadReceipt`).
    func directMessageIDs() -> Set<String> {
        var messageIDs = Set<String>()
        for (id, conversation) in conversationsByID {
            guard case .direct(let handle) = id, !handle.routingPeerID.isGeoDM else { continue }
            messageIDs.formUnion(conversation.messageIDs)
        }
        return messageIDs
    }

}

// MARK: - Diagnostics support

extension ConversationID {
    /// Short, log-safe description for audit/diagnostic lines. Direct
    /// conversations truncate the handle so full peer keys never hit logs.
    fileprivate var auditDescription: String {
        switch self {
        case .mesh:
            return "mesh"
        case .geohash(let geohash):
            return "geo:\(geohash)"
        case .direct(let handle):
            return "direct:\(handle.id.prefix(13))…"
        }
    }
}

#if DEBUG
// Test-only corruption hooks for `auditInvariants()` tests. The store is the
// sole writer by design — `Conversation`'s mutators are fileprivate and the
// store's backing collections are private — so the inconsistent states the
// audit exists to catch CANNOT be manufactured through the intent API. These
// DEBUG-only hooks deliberately bypass that lockdown to inject exactly those
// impossible states. Never call them outside tests.
extension Conversation {
    /// Points an existing message's index entry at the wrong position
    /// (positions 0 and 1 swap their index entries). Requires >= 2 messages.
    func _testCorruptIndexEntries() {
        guard messages.count >= 2 else { return }
        indexByMessageID[messages[0].id] = indexOffset + 1
        indexByMessageID[messages[1].id] = indexOffset
    }

    /// Drops a message's index entry entirely (count mismatch + missing).
    func _testRemoveIndexEntry(forMessageID messageID: String) {
        indexByMessageID.removeValue(forKey: messageID)
    }

    /// Swaps the first and last messages while keeping the index consistent,
    /// so ONLY the timestamp-order invariant is violated (requires the two
    /// messages to have distinct timestamps).
    func _testCorruptOrderingPreservingIndex() {
        guard messages.count >= 2 else { return }
        messages.swapAt(0, messages.count - 1)
        indexByMessageID[messages[0].id] = indexOffset
        indexByMessageID[messages[messages.count - 1].id] = indexOffset + messages.count - 1
    }
}

extension ConversationStore {
    /// Adds a map membership that the conversation does not actually hold.
    func _testRegisterPhantomMessageID(_ messageID: String, in id: ConversationID) {
        conversationIDsByMessageID[messageID, default: []].insert(id)
    }

    /// Drops a real map membership (conversation message missing from map).
    func _testUnregisterMessageID(_ messageID: String, from id: ConversationID) {
        conversationIDsByMessageID[messageID]?.remove(id)
        if conversationIDsByMessageID[messageID]?.isEmpty == true {
            conversationIDsByMessageID.removeValue(forKey: messageID)
        }
    }

    /// Appends past the conversation cap, bypassing trim (map kept exact so
    /// only the cap invariant is violated).
    func _testAppendBypassingCap(_ message: BitchatMessage, to id: ConversationID) {
        let conversation = conversation(for: id)
        conversation._testAppendBypassingTrim(message)
        conversationIDsByMessageID[message.id, default: []].insert(id)
    }

    /// Marks a nonexistent conversation unread without creating it.
    func _testInsertUnreadConversationID(_ id: ConversationID) {
        unreadConversations.insert(id)
    }

    /// Sets the selection directly, without `select(_:)`'s create-on-select.
    func _testSetSelectedConversationID(_ id: ConversationID?) {
        selectedConversationID = id
    }
}

extension Conversation {
    fileprivate func _testAppendBypassingTrim(_ message: BitchatMessage) {
        _timelineRevision &+= 1
        messages.append(message)
        indexByMessageID[message.id] = indexOffset + _messages.count - 1
    }
}
#endif

// MARK: - Public timeline derived views

extension ConversationStore {
    /// Removes a message by ID from whichever public (mesh/geohash)
    /// conversation contains it. Returns the removed message, if any.
    @discardableResult
    func removePublicMessage(withID messageID: String) -> BitchatMessage? {
        for id in conversationIDs(forMessageID: messageID) {
            switch id {
            case .mesh, .geohash:
                return removeMessage(withID: messageID, from: id)
            case .direct:
                continue
            }
        }
        return nil
    }
}
