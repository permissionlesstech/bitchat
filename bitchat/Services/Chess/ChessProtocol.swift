//
// ChessProtocol.swift
// bitchat
//
// Cross-platform wire protocol for BLE mesh / Nostr chess matches.
// Identical JSON schema on iOS (bitchat) and Android (bitchat-android).
//

import Foundation

public enum ChessColorPreference: String, Codable, Hashable, Sendable, CaseIterable {
    case white = "w"
    case random = "r"
    case black = "b"

    public var displayName: String {
        switch self {
        case .white: return "White"
        case .random: return "Random"
        case .black: return "Black"
        }
    }
}

public struct ChessWireMessage: Codable, Hashable, Sendable {
    public static let prefix = "[BCCHESS:v1]"

    public enum Kind: String, Codable, Hashable, Sendable {
        case invite
        case accept
        case decline
        case move
        case drawOffer = "draw_offer"
        case drawAccept = "draw_accept"
        case drawDecline = "draw_decline"
        case resign
        case timeout
        case rematch
    }

    public let t: Kind
    public let g: String
    public let tc: Int?
    public let inc: Int?
    public let col: String?
    public let elo: Int?
    public let gms: Int?
    public let pk: Int?
    public let ply: Int?
    public let u: String?
    public let ms: Int?
    public let loser: String?
    public let ng: String?

    public init(
        t: Kind,
        g: String,
        tc: Int? = nil,
        inc: Int? = nil,
        col: String? = nil,
        elo: Int? = nil,
        gms: Int? = nil,
        pk: Int? = nil,
        ply: Int? = nil,
        u: String? = nil,
        ms: Int? = nil,
        loser: String? = nil,
        ng: String? = nil
    ) {
        self.t = t
        self.g = g
        self.tc = tc
        self.inc = inc
        self.col = col
        self.elo = elo
        self.gms = gms
        self.pk = pk
        self.ply = ply
        self.u = u
        self.ms = ms
        self.loser = loser
        self.ng = ng
    }

    public func encode() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return Self.prefix + json
    }

    public static func decode(_ raw: String) -> ChessWireMessage? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Self.prefix) else { return nil }
        let jsonPart = String(trimmed.dropFirst(Self.prefix.count))
        guard let data = jsonPart.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ChessWireMessage.self, from: data)
    }

    public static func isChessWireMessage(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(Self.prefix)
    }

    /// Deterministic color resolution for challenger so both iOS and Android agree
    /// without contradiction when `col == "r"`. Uses FNV-1a 32-bit hash of `gameId`.
    public static func resolveChallengerColor(preference: ChessColorPreference, gameId: String) -> ChessColor {
        switch preference {
        case .white: return .white
        case .black: return .black
        case .random:
            var hash: UInt32 = 2166136261
            for byte in gameId.utf8 {
                hash ^= UInt32(byte)
                hash = hash &* 16777619
            }
            return (hash & 1) == 0 ? .white : .black
        }
    }

    public func chatSummary(senderName: String) -> String {
        switch t {
        case .invite:
            let control = ChessTimeControl(initialSeconds: tc ?? 600, incrementSeconds: inc ?? 0)
            let eloStr = elo.map { " (\($0))" } ?? ""
            return "♟️ \(senderName)\(eloStr) challenged you to Chess (\(control.displayLabel))"
        case .accept:
            return "♟️ \(senderName) accepted the Chess challenge"
        case .decline:
            return "♟️ \(senderName) declined the Chess challenge"
        case .move:
            return "♟️ Chess move: \(u ?? "")"
        case .drawOffer:
            return "♟️ \(senderName) offered a draw"
        case .drawAccept:
            return "♟️ \(senderName) accepted the draw"
        case .drawDecline:
            return "♟️ \(senderName) declined the draw"
        case .resign:
            return "♟️ \(senderName) resigned the Chess match"
        case .timeout:
            return "♟️ Chess match ended on time"
        case .rematch:
            return "♟️ \(senderName) wants a Chess rematch"
        }
    }
}
