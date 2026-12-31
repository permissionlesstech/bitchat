//
// ClipWireCodecs.swift
// bitchatClip
//
// Bit-compatible BitChat BLE TLV codecs and App Clip invocation URL parser
// keeping the App Clip target lean and free of full-app Nostr/Media coupling.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitNostrCore
import BitSecp256k1
import CryptoKit
import Foundation

// MARK: - BLE Wire TLV Codecs

/// Bit-compatible with `AnnouncementPacket` in `bitchat/Protocols/Packets.swift`.
struct ClipAnnouncementPacket: Equatable, Sendable {
    let nickname: String
    let noisePublicKey: Data
    let signingPublicKey: Data
    let directNeighbors: [Data]?
    let capabilities: PeerCapabilities?

    private enum TLVType: UInt8 {
        case nickname = 0x01
        case noisePublicKey = 0x02
        case signingPublicKey = 0x03
        case directNeighbors = 0x04
        case capabilities = 0x05
        case bridgeGeohash = 0x06
    }

    func encode() -> Data? {
        guard let nicknameData = nickname.data(using: .utf8),
              nicknameData.count <= 255,
              noisePublicKey.count == 32,
              signingPublicKey.count == 32 else {
            return nil
        }

        var writer = TLVWriter(
            lengthWidth: .oneByte,
            capacity: 2 + nicknameData.count + 2 + 32 + 2 + 32
        )
        writer.append(TLVType.nickname.rawValue, nicknameData)
        writer.append(TLVType.noisePublicKey.rawValue, noisePublicKey)
        writer.append(TLVType.signingPublicKey.rawValue, signingPublicKey)

        if let neighbors = directNeighbors, !neighbors.isEmpty {
            let prefixNeighbors = neighbors.prefix(10)
            let valid = prefixNeighbors.filter { $0.count == 8 }
            if !valid.isEmpty {
                var joined = Data()
                joined.reserveCapacity(valid.count * 8)
                for n in valid { joined.append(n) }
                writer.append(TLVType.directNeighbors.rawValue, joined)
            }
        }

        if let capabilities {
            let encodedCaps = capabilities.encoded()
            if encodedCaps.count <= 255 {
                writer.append(TLVType.capabilities.rawValue, encodedCaps)
            }
        }

        return writer.data
    }

    static func decode(from data: Data) -> ClipAnnouncementPacket? {
        var reader = TLVReader(data, lengthWidth: .oneByte)
        var nickname: String?
        var noisePublicKey: Data?
        var signingPublicKey: Data?
        var directNeighbors: [Data]?
        var capabilities: PeerCapabilities?

        loop: while true {
            switch reader.next(allowTrailingHeaderRemainder: true) {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let typeRaw, let value):
                guard let type = TLVType(rawValue: typeRaw) else { continue }
                switch type {
                case .nickname:
                    nickname = String(data: value, encoding: .utf8)
                case .noisePublicKey:
                    noisePublicKey = Data(value)
                case .signingPublicKey:
                    signingPublicKey = Data(value)
                case .directNeighbors:
                    if !value.isEmpty && value.count % 8 == 0 {
                        var neighbors: [Data] = []
                        let count = value.count / 8
                        for i in 0..<count {
                            let start = value.startIndex + i * 8
                            neighbors.append(Data(value[start..<(start + 8)]))
                        }
                        directNeighbors = neighbors
                    }
                case .capabilities:
                    capabilities = PeerCapabilities(encoded: Data(value))
                case .bridgeGeohash:
                    break
                }
            }
        }

        guard let nickname,
              let noisePublicKey, noisePublicKey.count == 32,
              let signingPublicKey, signingPublicKey.count == 32 else {
            return nil
        }

        return ClipAnnouncementPacket(
            nickname: nickname,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            directNeighbors: directNeighbors,
            capabilities: capabilities
        )
    }
}

/// Bit-compatible with `AuthenticatedPeerStatePacket` (`NoisePayloadType.authenticatedPeerState = 0x21`).
struct ClipAuthenticatedPeerState: Equatable, Sendable {
    static let currentVersion: UInt8 = 1
    let capabilities: PeerCapabilities
    let signingPublicKey: Data

    private enum TLVType: UInt8 {
        case capabilities = 0x01
        case signingPublicKey = 0x02
    }

    func encode() -> Data? {
        guard signingPublicKey.count == 32 else { return nil }
        let capabilityBytes = capabilities.encoded()
        guard !capabilityBytes.isEmpty, capabilityBytes.count <= 8 else { return nil }
        var writer = TLVWriter(lengthWidth: .oneByte, prefix: Data([Self.currentVersion]))
        writer.append(TLVType.capabilities.rawValue, capabilityBytes)
        writer.append(TLVType.signingPublicKey.rawValue, signingPublicKey)
        return writer.data
    }

    static func decode(from data: Data) -> ClipAuthenticatedPeerState? {
        guard data.first == Self.currentVersion else { return nil }
        var reader = TLVReader(data, lengthWidth: .oneByte, startOffset: 1)
        var capabilities: PeerCapabilities?
        var signingPublicKey: Data?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let typeRaw, let slice):
                guard let type = TLVType(rawValue: typeRaw) else { continue }
                let value = Data(slice)
                switch type {
                case .capabilities:
                    guard capabilities == nil, !value.isEmpty, value.count <= 8 else { return nil }
                    let decoded = PeerCapabilities(encoded: value)
                    guard decoded.encoded() == value else { return nil }
                    capabilities = decoded
                case .signingPublicKey:
                    guard signingPublicKey == nil, value.count == 32 else { return nil }
                    signingPublicKey = value
                }
            }
        }

        guard let capabilities, let signingPublicKey else { return nil }
        return ClipAuthenticatedPeerState(capabilities: capabilities, signingPublicKey: signingPublicKey)
    }
}

/// Bit-compatible with `PrivateMessagePacket` (`NoisePayloadType.privateMessage = 0x01`).
struct ClipPrivateMessagePacket: Equatable, Sendable {
    static let maxContentUTF8Bytes = 255
    static let maxExtendedContentUTF8Bytes = 16_000

    let messageID: String
    let content: String

    private enum TLVType: UInt8 {
        case messageID = 0x00
        case content = 0x01
        case extendedContent = 0x02
    }

    func encode() -> Data? {
        guard !messageID.isEmpty,
              let messageIDData = messageID.data(using: .utf8),
              messageIDData.count <= Self.maxContentUTF8Bytes,
              let contentData = content.data(using: .utf8),
              contentData.count <= Self.maxContentUTF8Bytes else {
            return nil
        }
        var data = Data()
        data.reserveCapacity(2 + messageIDData.count + 2 + contentData.count)
        data.append(TLVType.messageID.rawValue)
        data.append(UInt8(messageIDData.count))
        data.append(messageIDData)
        data.append(TLVType.content.rawValue)
        data.append(UInt8(contentData.count))
        data.append(contentData)
        return data
    }

    static func decode(from data: Data) -> ClipPrivateMessagePacket? {
        var cursor = data.startIndex
        var messageID: String?
        var content: String?

        while cursor < data.endIndex {
            let remaining = data.distance(from: cursor, to: data.endIndex)
            guard remaining >= 2 else { break }
            let typeRaw = data[cursor]
            cursor = data.index(after: cursor)
            guard let type = TLVType(rawValue: typeRaw) else { return nil }

            let length: Int
            switch type {
            case .messageID, .content:
                length = Int(data[cursor])
                cursor = data.index(after: cursor)
            case .extendedContent:
                guard data.distance(from: cursor, to: data.endIndex) >= 2 else { return nil }
                let hi = Int(data[cursor])
                let lo = Int(data[data.index(after: cursor)])
                length = (hi << 8) | lo
                cursor = data.index(cursor, offsetBy: 2)
                guard length <= Self.maxExtendedContentUTF8Bytes else { return nil }
            }

            guard data.distance(from: cursor, to: data.endIndex) >= length else { return nil }
            let valueEnd = data.index(cursor, offsetBy: length)
            let value = data[cursor..<valueEnd]
            cursor = valueEnd

            switch type {
            case .messageID:
                guard messageID == nil,
                      let decoded = String(data: value, encoding: .utf8),
                      !decoded.isEmpty else { return nil }
                messageID = decoded
            case .content, .extendedContent:
                guard content == nil,
                      let decoded = String(data: value, encoding: .utf8) else { return nil }
                content = decoded
            }
        }

        guard let messageID, let content else { return nil }
        return ClipPrivateMessagePacket(messageID: messageID, content: content)
    }
}

// MARK: - App Clip Invocation Parsing

struct ClipVerifiedInvitePeer: Equatable, Sendable {
    let nickname: String
    let noisePublicKey: Data
    let signingPublicKey: Data
    let nostrNpub: String
    let crewName: String?

    var shortPeerID: PeerID {
        PeerID(publicKey: noisePublicKey)
    }
}

enum ClipInvocationContext: Equatable, Sendable {
    case nearby(inviterHint: PeerID?)
    case verifiedFriend(ClipVerifiedInvitePeer)
    case verifiedCrew(ClipVerifiedInvitePeer)

    var bannerTitle: String {
        switch self {
        case .nearby:
            return "Chat with people nearby"
        case .verifiedFriend(let peer):
            return "@\(peer.nickname) invited you"
        case .verifiedCrew(let peer):
            return "Join \(peer.crewName ?? "group")"
        }
    }

    var targetShortPeerID: PeerID? {
        switch self {
        case .nearby(let hint):
            return hint
        case .verifiedFriend(let peer), .verifiedCrew(let peer):
            return peer.shortPeerID
        }
    }

    static func parse(url: URL) -> ClipInvocationContext {
        if let nearby = NearbyMeshInvite.parse(url: url) {
            return .nearby(inviterHint: nearby.inviterPeerID)
        }
        if let friend = parseFriendInvite(url: url) {
            return .verifiedFriend(friend)
        }
        if let crew = parseCrewInvite(url: url) {
            return .verifiedCrew(crew)
        }
        return .nearby(inviterHint: nil)
    }

    private static func base64URLDecode(_ raw: String) -> Data? {
        var base64 = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    private static func extractParams(from components: URLComponents) -> [String: String] {
        if let encodedFragment = components.percentEncodedFragment,
           !encodedFragment.isEmpty,
           let fragmentComponents = URLComponents(string: "https://invalid/?\(encodedFragment)"),
           let items = fragmentComponents.queryItems {
            let map = Dictionary(items.compactMap { item in
                item.value.map { (item.name, $0) }
            }, uniquingKeysWith: { first, _ in first })
            if map["b"] != nil {
                return map
            }
        }
        return Dictionary((components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func parseFriendInvite(url: URL) -> ClipVerifiedInvitePeer? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let path = components.path.lowercased()
        let validRoute = (scheme == "bitchat" && host == "invite")
            || (scheme == "https" && (host == "bitchat.free" || host == "www.bitchat.free") && (path == "/invite" || path == "/invite/"))
        guard validRoute else { return nil }

        let params = extractParams(from: components)
        if let v = params["v"], v != "1" { return nil }
        guard let kRaw = params["k"], let noiseKey = base64URLDecode(kRaw), noiseKey.count == 32,
              let sRaw = params["s"], let signingKey = base64URLDecode(sRaw), signingKey.count == 32,
              let rawNpub = params["p"]?.lowercased(),
              let (hrp, xonly) = try? Bech32.decode(rawNpub), hrp == "npub", xonly.count == 32,
              let bRaw = params["b"], let sig = base64URLDecode(bRaw), sig.count == 64 else {
            return nil
        }
        var preimage = Data("bitchat-invite-v1".utf8)
        preimage.append(noiseKey)
        preimage.append(signingKey)
        let digest = Data(SHA256.hash(data: preimage))
        guard BitSecp256k1.verifySchnorr(signature: sig, message: Array(digest), xonlyPublicKey: xonly) else {
            return nil
        }

        let nick = (params["n"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ClipVerifiedInvitePeer(
            nickname: nick.isEmpty ? "friend" : String(nick.prefix(32)),
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            nostrNpub: rawNpub,
            crewName: nil
        )
    }

    private static func parseCrewInvite(url: URL) -> ClipVerifiedInvitePeer? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let path = components.path.lowercased()
        let validRoute = (scheme == "bitchat" && host == "crew")
            || (scheme == "https" && (host == "bitchat.free" || host == "www.bitchat.free") && (path == "/crew" || path == "/crew/"))
        guard validRoute else { return nil }

        let params = extractParams(from: components)
        guard params["v"] == "1",
              let gRaw = params["g"], let groupID = base64URLDecode(gRaw), groupID.count == 16,
              let groupName = params["gn"]?.trimmingCharacters(in: .whitespacesAndNewlines), !groupName.isEmpty,
              let nick = params["n"]?.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty,
              let kRaw = params["k"], let noiseKey = base64URLDecode(kRaw), noiseKey.count == 32,
              let sRaw = params["s"], let signingKey = base64URLDecode(sRaw), signingKey.count == 32,
              let rawNpub = params["p"]?.lowercased(),
              let (hrp, xonly) = try? Bech32.decode(rawNpub), hrp == "npub", xonly.count == 32,
              let tRaw = params["t"], let token = base64URLDecode(tRaw), token.count == 8,
              let bRaw = params["b"], let sig = base64URLDecode(bRaw), sig.count == 64 else {
            return nil
        }
        let crewMode = params["c"] == "1"
        var preimage = Data("bitchat-crew-invite-v1".utf8)
        preimage.append(groupID)
        preimage.append(Data(groupName.utf8).sha256Hash())
        preimage.append(crewMode ? 0x01 : 0x00)
        preimage.append(noiseKey)
        preimage.append(signingKey)
        preimage.append(token)
        let digest = Data(SHA256.hash(data: preimage))
        guard BitSecp256k1.verifySchnorr(signature: sig, message: Array(digest), xonlyPublicKey: xonly) else {
            return nil
        }

        return ClipVerifiedInvitePeer(
            nickname: String(nick.prefix(32)),
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            nostrNpub: rawNpub,
            crewName: String(groupName.prefix(48))
        )
    }
}

// MARK: - Message Interactions (Reactions, Quoted Replies, Media Placeholders)

struct ClipParsedReaction: Equatable, Sendable {
    let targetShortID: String
    let emoji: String
}

struct ClipAggregatedReaction: Equatable, Identifiable, Sendable {
    let emoji: String
    let count: Int
    let includesCurrentUser: Bool

    var id: String { emoji }
}

struct ClipParsedReply: Equatable, Sendable {
    let quotedSender: String
    let quotedSnippet: String
    let body: String
}

/// Bit-compatible lightweight subset of `MessageInteractionCodec` so reactions
/// (`[react:<id8>:<emoji>]`), quoted replies (`> @sender: snippet\nbody`), and
/// media markers (`[voice]`, `[image]`, `[file]`) from full-app peers render
/// cleanly inside the App Clip instead of showing raw control syntax.
enum ClipMessageInteractions {
    static let quickReactionPalette: [String] = ["👍", "❤️", "😂", "😮", "🔥"]
    static let reactionTargetPrefixLength = 8

    static func shortID(for messageID: String) -> String {
        String(messageID.prefix(reactionTargetPrefixLength))
    }

    static func encodeReaction(emoji: String, toMessageID messageID: String) -> String {
        let cleanEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        return "[react:\(shortID(for: messageID)):\(cleanEmoji)]"
    }

    static func parseReaction(from content: String) -> ClipParsedReaction? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 11,
              trimmed.hasPrefix("[react:"),
              trimmed.hasSuffix("]") else {
            return nil
        }
        let inner = trimmed.dropFirst("[react:".count).dropLast()
        guard let sep = inner.firstIndex(of: ":") else { return nil }
        let targetShortID = String(inner[..<sep])
        let emoji = String(inner[inner.index(after: sep)...])
        guard !targetShortID.isEmpty,
              targetShortID.count <= 16,
              !emoji.isEmpty,
              emoji.count <= 4 else {
            return nil
        }
        return ClipParsedReaction(targetShortID: targetShortID, emoji: emoji)
    }

    static func parseReply(from content: String) -> ClipParsedReply? {
        guard content.hasPrefix("> @"),
              let newlineIndex = content.firstIndex(of: "\n") else {
            return nil
        }
        let header = content[content.index(content.startIndex, offsetBy: 3)..<newlineIndex]
        guard let colonRange = header.range(of: ": ") else { return nil }
        let sender = String(header[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        let snippet = String(header[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        let body = String(content[content.index(after: newlineIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty, !snippet.isEmpty, !body.isEmpty else { return nil }
        return ClipParsedReply(quotedSender: sender, quotedSnippet: snippet, body: body)
    }

    static func displayBody(for content: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[voice]") { return "Voice message" }
        if trimmed.hasPrefix("[image]") { return "Photo" }
        if trimmed.hasPrefix("[file]") { return "File" }
        return content
    }

    struct ReactionSummary {
        let reactionsByMessageID: [String: [ClipAggregatedReaction]]
        let consumedControlMessageIDs: Set<String>
    }

    static func aggregateReactions(in messages: [ClipChatMessage]) -> ReactionSummary {
        var reactionMessages: [(message: ClipChatMessage, parsed: ClipParsedReaction, targetKey: String)] = []
        var neededShortIDs = Set<String>()
        for message in messages {
            if let parsed = parseReaction(from: message.content) {
                let key = parsed.targetShortID.lowercased()
                reactionMessages.append((message, parsed, key))
                neededShortIDs.insert(key)
            }
        }
        guard !reactionMessages.isEmpty else {
            return ReactionSummary(reactionsByMessageID: [:], consumedControlMessageIDs: [])
        }

        var targetIDByShortID: [String: String] = [:]
        for message in messages where parseReaction(from: message.content) == nil {
            let directKey = shortID(for: message.id).lowercased()
            if neededShortIDs.contains(directKey) {
                targetIDByShortID[directKey] = message.id
            }
            if message.privatePeerID == nil {
                let stable = MeshMessageIdentity.stableID(
                    senderIDHex: message.senderPeerID.toShort().id,
                    timestampMs: MeshMessageIdentity.millisecondTimestamp(message.timestamp),
                    content: message.content
                )
                let stableKey = shortID(for: stable).lowercased()
                if neededShortIDs.contains(stableKey) {
                    targetIDByShortID[stableKey] = message.id
                }
            }
        }

        var actorsByTargetAndEmoji: [String: [String: Set<String>]] = [:]
        var emojiOrderByTarget: [String: [String]] = [:]
        var consumedIDs = Set<String>()

        for (message, parsed, targetKey) in reactionMessages {
            consumedIDs.insert(message.id)
            guard let targetMessageID = targetIDByShortID[targetKey] else {
                continue
            }
            let actorKey = message.isFromSelf ? "__me__" : message.senderPeerID.id
            let wasPresent = actorsByTargetAndEmoji[targetMessageID, default: [:]][parsed.emoji, default: []].contains(actorKey)
            if wasPresent {
                actorsByTargetAndEmoji[targetMessageID]?[parsed.emoji]?.remove(actorKey)
                if actorsByTargetAndEmoji[targetMessageID]?[parsed.emoji]?.isEmpty == true {
                    actorsByTargetAndEmoji[targetMessageID]?.removeValue(forKey: parsed.emoji)
                }
            } else {
                actorsByTargetAndEmoji[targetMessageID, default: [:]][parsed.emoji, default: []].insert(actorKey)
                if emojiOrderByTarget[targetMessageID]?.contains(parsed.emoji) != true {
                    emojiOrderByTarget[targetMessageID, default: []].append(parsed.emoji)
                }
            }
        }

        var result: [String: [ClipAggregatedReaction]] = [:]
        for (targetID, byEmoji) in actorsByTargetAndEmoji where !byEmoji.isEmpty {
            let order = emojiOrderByTarget[targetID] ?? Array(byEmoji.keys)
            let items: [ClipAggregatedReaction] = order.compactMap { emoji in
                guard let actors = byEmoji[emoji], !actors.isEmpty else { return nil }
                return ClipAggregatedReaction(
                    emoji: emoji,
                    count: actors.count,
                    includesCurrentUser: actors.contains("__me__")
                )
            }
            if !items.isEmpty {
                result[targetID] = items
            }
        }
        return ReactionSummary(
            reactionsByMessageID: result,
            consumedControlMessageIDs: consumedIDs
        )
    }
}
