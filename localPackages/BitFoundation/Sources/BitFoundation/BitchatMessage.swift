//
// BitchatMessage.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import class Foundation.DateFormatter

import struct Foundation.Date
import struct Foundation.UUID

/// Represents a user-visible message in the BitChat system.
/// Handles both broadcast messages and private encrypted messages,
/// with support for mentions, replies, and delivery tracking.
/// - Note: This is the primary data model for chat messages
public struct BitchatMessage: Codable, Equatable, Identifiable, Sendable {
    /// Immutable heap-backed payload for the 12 fixed fields so copying,
    /// appending, and shifting `BitchatMessage` values in arrays retains a
    /// single reference instead of copying ~160 bytes and ~7 ARC objects per
    /// element, while keeping `deliveryStatus` inline for zero-allocation
    /// value-type updates.
    private final class Storage: Equatable, Sendable {
        let id: String
        let sender: String
        let content: String
        let timestamp: Date
        let isRelay: Bool
        let originalSender: String?
        let isPrivate: Bool
        let recipientNickname: String?
        let senderPeerID: PeerID?
        let mentions: [String]?
        let isBridged: Bool
        let isSystemNotice: Bool

        init(
            id: String,
            sender: String,
            content: String,
            timestamp: Date,
            isRelay: Bool,
            originalSender: String?,
            isPrivate: Bool,
            recipientNickname: String?,
            senderPeerID: PeerID?,
            mentions: [String]?,
            isBridged: Bool,
            isSystemNotice: Bool
        ) {
            self.id = id
            self.sender = sender
            self.content = content
            self.timestamp = timestamp
            self.isRelay = isRelay
            self.originalSender = originalSender
            self.isPrivate = isPrivate
            self.recipientNickname = recipientNickname
            self.senderPeerID = senderPeerID
            self.mentions = mentions
            self.isBridged = isBridged
            self.isSystemNotice = isSystemNotice
        }

        static func == (lhs: Storage, rhs: Storage) -> Bool {
            if lhs === rhs { return true }
            return lhs.id == rhs.id
                && lhs.sender == rhs.sender
                && lhs.content == rhs.content
                && lhs.timestamp == rhs.timestamp
                && lhs.isRelay == rhs.isRelay
                && lhs.originalSender == rhs.originalSender
                && lhs.isPrivate == rhs.isPrivate
                && lhs.recipientNickname == rhs.recipientNickname
                && lhs.senderPeerID == rhs.senderPeerID
                && lhs.mentions == rhs.mentions
                && lhs.isBridged == rhs.isBridged
                && lhs.isSystemNotice == rhs.isSystemNotice
        }
    }

    private let storage: Storage
    public var deliveryStatus: DeliveryStatus // Delivery tracking

    public var id: String { storage.id }
    public var sender: String { storage.sender }
    public var content: String { storage.content }
    public var timestamp: Date { storage.timestamp }
    public var isRelay: Bool { storage.isRelay }
    public var originalSender: String? { storage.originalSender }
    public var isPrivate: Bool { storage.isPrivate }
    public var recipientNickname: String? { storage.recipientNickname }
    public var senderPeerID: PeerID? { storage.senderPeerID }
    public var mentions: [String]? { storage.mentions }
    /// True when this message reached us across a mesh bridge (signed by its
    /// author for an internet rendezvous) rather than over local radio.
    public var isBridged: Bool { storage.isBridged }
    /// True when the app itself wrote this row as a notice in its own voice
    /// (command output, status lines). Such a row is drawn without a sender
    /// and without user actions, so only local code may set this. A row
    /// built from received data never carries it, whatever name its sender
    /// chose: "system" is a nickname anyone can announce.
    public var isSystemNotice: Bool { storage.isSystemNotice }

    // Codable implementation
    enum CodingKeys: String, CodingKey {
        case id, sender, content, timestamp, isRelay, originalSender
        case isPrivate, recipientNickname, senderPeerID, mentions, deliveryStatus
        case isBridged, isSystemNotice
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let sender = try container.decode(String.self, forKey: .sender)
        let content = try container.decode(String.self, forKey: .content)
        let timestamp = try container.decode(Date.self, forKey: .timestamp)
        let isRelay = try container.decode(Bool.self, forKey: .isRelay)
        let originalSender = try container.decodeIfPresent(String.self, forKey: .originalSender)
        let isPrivate = try container.decode(Bool.self, forKey: .isPrivate)
        let recipientNickname = try container.decodeIfPresent(String.self, forKey: .recipientNickname)
        let senderPeerID = try container.decodeIfPresent(PeerID.self, forKey: .senderPeerID)
        let mentions = try container.decodeIfPresent([String].self, forKey: .mentions)
        // Archives written while the field was optional omit it for public
        // messages; absent means the message never entered a send pipeline.
        let deliveryStatus = try container.decodeIfPresent(DeliveryStatus.self, forKey: .deliveryStatus) ?? .notSentYet
        // Absent in archives written before bridging existed.
        let isBridged = try container.decodeIfPresent(Bool.self, forKey: .isBridged) ?? false
        // Archives written before the flag existed marked a notice by its
        // sender name alone; keep reading those rows the way they were drawn.
        let isSystemNotice = try container.decodeIfPresent(Bool.self, forKey: .isSystemNotice)
            ?? (sender == "system")
        self.storage = Storage(
            id: id,
            sender: sender,
            content: content,
            timestamp: timestamp,
            isRelay: isRelay,
            originalSender: originalSender,
            isPrivate: isPrivate,
            recipientNickname: recipientNickname,
            senderPeerID: senderPeerID,
            mentions: mentions,
            isBridged: isBridged,
            isSystemNotice: isSystemNotice
        )
        self.deliveryStatus = deliveryStatus
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(storage.id, forKey: .id)
        try container.encode(storage.sender, forKey: .sender)
        try container.encode(storage.content, forKey: .content)
        try container.encode(storage.timestamp, forKey: .timestamp)
        try container.encode(storage.isRelay, forKey: .isRelay)
        try container.encodeIfPresent(storage.originalSender, forKey: .originalSender)
        try container.encode(storage.isPrivate, forKey: .isPrivate)
        try container.encodeIfPresent(storage.recipientNickname, forKey: .recipientNickname)
        try container.encodeIfPresent(storage.senderPeerID, forKey: .senderPeerID)
        try container.encodeIfPresent(storage.mentions, forKey: .mentions)
        try container.encode(deliveryStatus, forKey: .deliveryStatus)
        try container.encode(storage.isBridged, forKey: .isBridged)
        try container.encode(storage.isSystemNotice, forKey: .isSystemNotice)
    }

    public init(
        id: String? = nil,
        sender: String,
        content: String,
        timestamp: Date,
        isRelay: Bool,
        originalSender: String? = nil,
        isPrivate: Bool = false,
        recipientNickname: String? = nil,
        senderPeerID: PeerID? = nil,
        mentions: [String]? = nil,
        deliveryStatus: DeliveryStatus? = nil,
        isBridged: Bool = false,
        isSystemNotice: Bool = false
    ) {
        self.storage = Storage(
            id: id ?? UUID().uuidString,
            sender: sender,
            content: content,
            timestamp: timestamp,
            isRelay: isRelay,
            originalSender: originalSender,
            isPrivate: isPrivate,
            recipientNickname: recipientNickname,
            senderPeerID: senderPeerID,
            mentions: mentions,
            isBridged: isBridged,
            isSystemNotice: isSystemNotice
        )
        self.deliveryStatus = deliveryStatus ?? (isPrivate ? .sending : .notSentYet)
    }

    /// Returns a copy of this message with an updated delivery status.
    public func withDeliveryStatus(_ status: DeliveryStatus) -> BitchatMessage {
        var copy = self
        copy.deliveryStatus = status
        return copy
    }
}

// MARK: - Content Scan

extension BitchatMessage {
    /// What a message row derives from `content`: the payment links rendered
    /// as chips and whether the text collapses behind "show more". Deriving
    /// them takes several regex passes over the content, so the UI caches the
    /// result in a bounded `@MainActor` render cache.
    public struct ContentScan: Equatable, Sendable {
        public let cashuLinks: [String]
        public let lightningLinks: [String]
        public let isLongForDisplay: Bool

        public init(cashuLinks: [String], lightningLinks: [String], isLongForDisplay: Bool) {
            self.cashuLinks = cashuLinks
            self.lightningLinks = lightningLinks
            self.isLongForDisplay = isLongForDisplay
        }
    }
}

// MARK: - Helpers

extension BitchatMessage {
    
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
    
    public var formattedTimestamp: String {
        Self.timestampFormatter.string(from: timestamp)
    }
}
