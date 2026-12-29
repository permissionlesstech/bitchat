//
// EncryptedHistoryModels.swift
// bitchat
//
// Disappearing timer enum, deletion tombstones, and persisted history snapshot
// wire/storage models for EncryptedHistoryStore.
//
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import Foundation

/// Per-conversation message retention window.
enum DisappearingTimer: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case off
    case hours24
    case days7
    case ephemeral

    var id: String { rawValue }

    /// Retention duration in seconds. `nil` means keep until cleared/wiped;
    /// `0` means RAM-only (never written to disk).
    var duration: TimeInterval? {
        switch self {
        case .off: return nil
        case .hours24: return 24 * 60 * 60
        case .days7: return 7 * 24 * 60 * 60
        case .ephemeral: return 0
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return String(localized: "timer.short.off", defaultValue: "Off", comment: "Short label when disappearing messages are off")
        case .hours24: return String(localized: "timer.short.24h", defaultValue: "24h", comment: "Short label for 24-hour disappearing messages")
        case .days7: return String(localized: "timer.short.7d", defaultValue: "7d", comment: "Short label for 7-day disappearing messages")
        case .ephemeral: return String(localized: "timer.short.ephemeral", defaultValue: "RAM only", comment: "Short label for RAM-only ephemeral chat")
        }
    }

    var displayName: String {
        switch self {
        case .off: return String(localized: "timer.display.off", defaultValue: "Keep history", comment: "Menu label for keeping encrypted chat history")
        case .hours24: return String(localized: "timer.display.24h", defaultValue: "Disappear after 24 hours", comment: "Menu label for 24-hour disappearing messages")
        case .days7: return String(localized: "timer.display.7d", defaultValue: "Disappear after 7 days", comment: "Menu label for 7-day disappearing messages")
        case .ephemeral: return String(localized: "timer.display.ephemeral", defaultValue: "Ephemeral (don't save)", comment: "Menu label for RAM-only ephemeral messages")
        }
    }

    /// Privacy strictness rank used when reconciling timers across peer ID
    /// aliases: ephemeral (RAM-only) > 24h > 7d > off.
    var strictnessRank: Int {
        switch self {
        case .off: return 0
        case .days7: return 1
        case .hours24: return 2
        case .ephemeral: return 3
        }
    }

    /// Returns the stricter (more privacy-preserving) of two timers.
    static func stricter(_ lhs: DisappearingTimer, _ rhs: DisappearingTimer) -> DisappearingTimer {
        lhs.strictnessRank >= rhs.strictnessRank ? lhs : rhs
    }

    var iconName: String {
        switch self {
        case .off: return "clock.arrow.circlepath"
        case .hours24, .days7: return "timer"
        case .ephemeral: return "flame"
        }
    }
}


extension EncryptedHistoryStore {
    /// A deleted message of one `nostr_` thread. It blocks that thread only,
    /// so deleting one identity's chat never hides another identity's copy
    /// of the same message ID.
    struct ThreadTombstone: Codable, Hashable, Sendable {
        let threadID: String
        let messageID: String
    }

    struct Snapshot: Codable, Equatable, Sendable {
        static let currentVersion = 1

        let version: Int
        var messagesByPeerID: [String: [BitchatMessage]]
        var timersByPeerID: [String: DisappearingTimer]
        var unreadPeerIDs: [String]
        var firstUnreadMessageIDByPeerID: [String: String]
        var nostrKeyMapping: [String: String]
        var geoDMGeohashByPeerID: [String: String]
        var nostrWireModesByPubkey: [String: String]
        var sentReadReceipts: [String]
        /// The subset of `sentReadReceipts` whose READ was withheld, never sent.
        var withheldReadReceipts: [String]
        /// Handled reads in `nostr_` threads, per thread.
        var scopedReadReceipts: [ScopedReadReceipt]
        /// The subset of `scopedReadReceipts` whose READ was withheld.
        var scopedWithheldReadReceipts: [ScopedReadReceipt]
        /// BitChat messages pre-inserted via NSE push handoff that still owe
        /// their initial Nostr `DELIVERED` ACK once live relay replay arrives.
        var pendingPushHandoffAcks: [PendingPushHandoffAck]
        /// Deleted message IDs of mesh and Noise-key threads.
        var deletedMessageIDs: [String]
        /// Deleted messages of `nostr_` threads, per thread.
        var deletedThreadMessages: [ThreadTombstone]
        var deletedBeforeByKey: [String: Date]

        init(
            version: Int = currentVersion,
            messagesByPeerID: [String: [BitchatMessage]] = [:],
            timersByPeerID: [String: DisappearingTimer] = [:],
            unreadPeerIDs: [String] = [],
            firstUnreadMessageIDByPeerID: [String: String] = [:],
            nostrKeyMapping: [String: String] = [:],
            geoDMGeohashByPeerID: [String: String] = [:],
            nostrWireModesByPubkey: [String: String] = [:],
            sentReadReceipts: [String] = [],
            withheldReadReceipts: [String] = [],
            scopedReadReceipts: [ScopedReadReceipt] = [],
            scopedWithheldReadReceipts: [ScopedReadReceipt] = [],
            pendingPushHandoffAcks: [PendingPushHandoffAck] = [],
            deletedMessageIDs: [String] = [],
            deletedThreadMessages: [ThreadTombstone] = [],
            deletedBeforeByKey: [String: Date] = [:]
        ) {
            self.version = version
            self.messagesByPeerID = messagesByPeerID
            self.timersByPeerID = timersByPeerID
            self.unreadPeerIDs = unreadPeerIDs
            self.firstUnreadMessageIDByPeerID = firstUnreadMessageIDByPeerID
            self.nostrKeyMapping = nostrKeyMapping
            self.geoDMGeohashByPeerID = geoDMGeohashByPeerID
            self.nostrWireModesByPubkey = nostrWireModesByPubkey
            self.sentReadReceipts = sentReadReceipts
            self.withheldReadReceipts = withheldReadReceipts
            self.scopedReadReceipts = scopedReadReceipts
            self.scopedWithheldReadReceipts = scopedWithheldReadReceipts
            self.pendingPushHandoffAcks = pendingPushHandoffAcks
            self.deletedMessageIDs = deletedMessageIDs
            self.deletedThreadMessages = deletedThreadMessages
            self.deletedBeforeByKey = deletedBeforeByKey
        }

        private enum CodingKeys: String, CodingKey {
            case version
            case messagesByPeerID
            case timersByPeerID
            case unreadPeerIDs
            case firstUnreadMessageIDByPeerID
            case nostrKeyMapping
            case geoDMGeohashByPeerID
            case nostrWireModesByPubkey
            case sentReadReceipts
            case withheldReadReceipts
            case scopedReadReceipts
            case scopedWithheldReadReceipts
            case pendingPushHandoffAcks
            case deletedMessageIDs
            case deletedThreadMessages
            case deletedBeforeByKey
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.version = try container.decode(Int.self, forKey: .version)
            self.messagesByPeerID = try container.decode([String: [BitchatMessage]].self, forKey: .messagesByPeerID)
            self.timersByPeerID = try container.decode([String: DisappearingTimer].self, forKey: .timersByPeerID)
            self.unreadPeerIDs = try container.decode([String].self, forKey: .unreadPeerIDs)
            self.firstUnreadMessageIDByPeerID = try container.decodeIfPresent([String: String].self, forKey: .firstUnreadMessageIDByPeerID) ?? [:]
            self.nostrKeyMapping = try container.decode([String: String].self, forKey: .nostrKeyMapping)
            self.geoDMGeohashByPeerID = try container.decodeIfPresent([String: String].self, forKey: .geoDMGeohashByPeerID) ?? [:]
            self.nostrWireModesByPubkey = try container.decodeIfPresent([String: String].self, forKey: .nostrWireModesByPubkey) ?? [:]
            self.sentReadReceipts = try container.decodeIfPresent([String].self, forKey: .sentReadReceipts) ?? []
            self.withheldReadReceipts = try container.decodeIfPresent([String].self, forKey: .withheldReadReceipts) ?? []
            self.scopedReadReceipts = try container.decodeIfPresent(
                [ScopedReadReceipt].self, forKey: .scopedReadReceipts
            ) ?? []
            self.scopedWithheldReadReceipts = try container.decodeIfPresent(
                [ScopedReadReceipt].self, forKey: .scopedWithheldReadReceipts
            ) ?? []
            self.pendingPushHandoffAcks = try container.decodeIfPresent(
                [PendingPushHandoffAck].self, forKey: .pendingPushHandoffAcks
            ) ?? []
            self.deletedMessageIDs = try container.decodeIfPresent([String].self, forKey: .deletedMessageIDs) ?? []
            self.deletedThreadMessages = try container.decodeIfPresent(
                [ThreadTombstone].self, forKey: .deletedThreadMessages
            ) ?? []
            self.deletedBeforeByKey = try container.decodeIfPresent([String: Date].self, forKey: .deletedBeforeByKey) ?? [:]
            if !container.contains(.pendingPushHandoffAcks) {
                let legacy = try decoder.container(keyedBy: LegacyKeys.self)
                let ids = try legacy.decodeIfPresent([String].self, forKey: .pendingPushHandoffAckIDs) ?? []
                migratePendingPushHandoffAcks(Set(ids))
            }
            if !container.contains(.scopedReadReceipts) {
                movePlainReadRecordsIntoNostrThreads()
            }
        }

        private enum LegacyKeys: String, CodingKey { case pendingPushHandoffAckIDs }

        /// v2.2.2 saved only bare IDs. Don't guess between account threads
        /// or attach a marker to a location DM with the same ID.
        private mutating func migratePendingPushHandoffAcks(_ ids: Set<String>) {
            guard !ids.isEmpty else { return }
            var candidates: [String: [String]] = [:]
            for (thread, messages) in messagesByPeerID where geoDMGeohashByPeerID[thread] == nil {
                for message in messages where ids.contains(message.id) {
                    candidates[message.id, default: []].append(thread)
                }
            }
            for (id, threads) in candidates where threads.count == 1 {
                pendingPushHandoffAcks.append(PendingPushHandoffAck(
                    threadID: threads[0], messageID: id, recipientPubkeyHex: nil
                ))
            }
        }

        /// One-time step for a snapshot written before `nostr_` threads had
        /// their own READ records. A plain record whose message sits only in
        /// `nostr_` threads moves into those threads. A plain record whose
        /// message also sits in a mesh or Noise-key thread stays plain,
        /// because that thread may be the one that was read.
        private mutating func movePlainReadRecordsIntoNostrThreads() {
            var threadIDsByMessageID: [String: [String]] = [:]
            var plainThreadMessageIDs = Set<String>()
            for (rawPeerID, messages) in messagesByPeerID {
                let threadID = ScopedReadReceipt.threadID(for: PeerID(str: rawPeerID))
                for message in messages {
                    if let threadID {
                        threadIDsByMessageID[message.id, default: []].append(threadID)
                    } else {
                        plainThreadMessageIDs.insert(message.id)
                    }
                }
            }
            let withheld = Set(withheldReadReceipts)
            var moved = Set<String>()
            for messageID in sentReadReceipts where !plainThreadMessageIDs.contains(messageID) {
                guard let threadIDs = threadIDsByMessageID[messageID] else { continue }
                moved.insert(messageID)
                for threadID in threadIDs {
                    let record = ScopedReadReceipt(threadID: threadID, messageID: messageID)
                    scopedReadReceipts.append(record)
                    if withheld.contains(messageID) {
                        scopedWithheldReadReceipts.append(record)
                    }
                }
            }
            sentReadReceipts.removeAll { moved.contains($0) }
            withheldReadReceipts.removeAll { moved.contains($0) }
        }

        var isEmpty: Bool {
            messagesByPeerID.values.allSatisfy(\.isEmpty)
                && timersByPeerID.isEmpty
                && deletedMessageIDs.isEmpty
                && deletedThreadMessages.isEmpty
                && deletedBeforeByKey.isEmpty
        }
    }

    nonisolated static let maxMessagesPerConversation = 500
    nonisolated static let maxDeletedMessageIDs = 512
}

extension EncryptedHistoryStore.Snapshot {
    /// Older builds stored a location DM thread under `PeerID(nostr_: pubkey)`,
    /// the key that an account DM thread with the same pubkey also uses. Moves
    /// each such thread (it has a geohash binding) to its geohash key, so the
    /// two identities never share a thread.
    func movingLocationThreadsToGeohashKeys() -> Self {
        var moved = self
        for (rawPeerID, geohash) in geoDMGeohashByPeerID {
            guard let pubkey = nostrKeyMapping[rawPeerID],
                  PeerID(str: rawPeerID) == PeerID(nostr_: pubkey) else { continue }
            moved.moveThread(from: PeerID(str: rawPeerID), to: PeerID(nostr_: pubkey, geohash: geohash))
        }
        return moved
    }

    private mutating func moveThread(from source: PeerID, to destination: PeerID) {
        let old = source.id
        let new = destination.id
        if let messages = messagesByPeerID.removeValue(forKey: old) {
            // Incoming rows carry the thread key as their sender.
            let rekeyed = messages.map { message in
                message.senderPeerID == source ? message.withSenderPeerID(destination) : message
            }
            if let existing = messagesByPeerID[new] {
                var seenIDs = Set<String>()
                messagesByPeerID[new] = (existing + rekeyed)
                    .filter { seenIDs.insert($0.id).inserted }
                    .sorted { $0.timestamp < $1.timestamp }
            } else {
                messagesByPeerID[new] = rekeyed
            }
        }
        if let timer = timersByPeerID.removeValue(forKey: old) {
            timersByPeerID[new] = DisappearingTimer.stricter(timersByPeerID[new] ?? .off, timer)
        }
        if unreadPeerIDs.contains(old) {
            unreadPeerIDs.removeAll { $0 == old || $0 == new }
            unreadPeerIDs.append(new)
        }
        nostrKeyMapping[new] = nostrKeyMapping.removeValue(forKey: old)
        geoDMGeohashByPeerID[new] = geoDMGeohashByPeerID.removeValue(forKey: old)
        if let cutoff = deletedBeforeByKey.removeValue(forKey: old) {
            deletedBeforeByKey[new] = max(deletedBeforeByKey[new] ?? cutoff, cutoff)
        }
    }
}
