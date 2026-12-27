//
// ChessEngine.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

public enum ChessColor: String, Codable, Hashable, Sendable {
    case white = "w"
    case black = "b"

    public var opposite: ChessColor {
        self == .white ? .black : .white
    }
}

public enum ChessPieceType: String, Codable, Hashable, Sendable, CaseIterable {
    case king = "k"
    case queen = "q"
    case rook = "r"
    case bishop = "b"
    case knight = "n"
    case pawn = "p"

    public var materialValue: Int {
        switch self {
        case .pawn: return 1
        case .knight, .bishop: return 3
        case .rook: return 5
        case .queen: return 9
        case .king: return 0
        }
    }

    public var sanLetter: String {
        switch self {
        case .king: return "K"
        case .queen: return "Q"
        case .rook: return "R"
        case .bishop: return "B"
        case .knight: return "N"
        case .pawn: return ""
        }
    }

    public static let promotionChoices: [ChessPieceType] = [.queen, .rook, .bishop, .knight]
}

public struct ChessPiece: Codable, Hashable, Sendable {
    public let color: ChessColor
    public let type: ChessPieceType

    public init(color: ChessColor, type: ChessPieceType) {
        self.color = color
        self.type = type
    }

    public var fenChar: Character {
        let base: Character
        switch type {
        case .king: base = "k"
        case .queen: base = "q"
        case .rook: base = "r"
        case .bishop: base = "b"
        case .knight: base = "n"
        case .pawn: base = "p"
        }
        return color == .white ? Character(base.uppercased()) : base
    }

    public static func fromFEN(_ ch: Character) -> ChessPiece? {
        let color: ChessColor = ch.isUppercase ? .white : .black
        switch ch.lowercased() {
        case "k": return ChessPiece(color: color, type: .king)
        case "q": return ChessPiece(color: color, type: .queen)
        case "r": return ChessPiece(color: color, type: .rook)
        case "b": return ChessPiece(color: color, type: .bishop)
        case "n": return ChessPiece(color: color, type: .knight)
        case "p": return ChessPiece(color: color, type: .pawn)
        default: return nil
        }
    }

    public var unicodeSymbol: String {
        switch (color, type) {
        case (.white, .king): return "♔"
        case (.white, .queen): return "♕"
        case (.white, .rook): return "♖"
        case (.white, .bishop): return "♗"
        case (.white, .knight): return "♘"
        case (.white, .pawn): return "♙"
        case (.black, .king): return "♚"
        case (.black, .queen): return "♛"
        case (.black, .rook): return "♜"
        case (.black, .bishop): return "♝"
        case (.black, .knight): return "♞"
        case (.black, .pawn): return "♟"
        }
    }
}

/// 0-indexed board square: file 0..7 ('a'..'h'), rank 0..7 ('1'..'8').
public struct ChessSquare: Codable, Hashable, Sendable {
    public let file: Int
    public let rank: Int

    public init?(file: Int, rank: Int) {
        guard (0..<8).contains(file), (0..<8).contains(rank) else { return nil }
        self.file = file
        self.rank = rank
    }

    public init(uncheckedFile file: Int, rank: Int) {
        self.file = file
        self.rank = rank
    }

    public init?(algebraic: String) {
        let chars = Array(algebraic.lowercased())
        guard chars.count == 2,
              let fAscii = chars[0].asciiValue,
              let rAscii = chars[1].asciiValue else { return nil }
        let f = Int(fAscii) - Int(Character("a").asciiValue!)
        let r = Int(rAscii) - Int(Character("1").asciiValue!)
        guard (0..<8).contains(f), (0..<8).contains(r) else { return nil }
        self.file = f
        self.rank = r
    }

    public var index: Int { rank * 8 + file }

    public var isLightSquare: Bool { (file + rank) % 2 == 1 }

    public var algebraic: String {
        let f = Character(UnicodeScalar(Int(Character("a").asciiValue!) + file)!)
        let r = Character(UnicodeScalar(Int(Character("1").asciiValue!) + rank)!)
        return "\(f)\(r)"
    }
}

public struct ChessMove: Codable, Hashable, Sendable {
    public let from: ChessSquare
    public let to: ChessSquare
    public let promotion: ChessPieceType?

    public init(from: ChessSquare, to: ChessSquare, promotion: ChessPieceType? = nil) {
        self.from = from
        self.to = to
        self.promotion = promotion
    }

    public var uci: String {
        let promo = promotion?.rawValue ?? ""
        return "\(from.algebraic)\(to.algebraic)\(promo)"
    }

    public init?(uci: String) {
        let s = uci.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard s.count == 4 || s.count == 5 else { return nil }
        let chars = Array(s)
        guard let from = ChessSquare(algebraic: String(chars[0...1])),
              let to = ChessSquare(algebraic: String(chars[2...3])) else { return nil }
        var promo: ChessPieceType? = nil
        if chars.count == 5 {
            switch chars[4] {
            case "q": promo = .queen
            case "r": promo = .rook
            case "b": promo = .bishop
            case "n": promo = .knight
            default: return nil
            }
        }
        self.from = from
        self.to = to
        self.promotion = promo
    }
}

public struct CastlingRights: Codable, Hashable, Sendable {
    public var whiteKingside: Bool
    public var whiteQueenside: Bool
    public var blackKingside: Bool
    public var blackQueenside: Bool

    public var fenString: String {
        var s = ""
        if whiteKingside { s.append("K") }
        if whiteQueenside { s.append("Q") }
        if blackKingside { s.append("k") }
        if blackQueenside { s.append("q") }
        return s.isEmpty ? "-" : s
    }

    public static func fromFEN(_ s: String) -> CastlingRights {
        CastlingRights(
            whiteKingside: s.contains("K"),
            whiteQueenside: s.contains("Q"),
            blackKingside: s.contains("k"),
            blackQueenside: s.contains("q")
        )
    }
}

public enum ChessTerminationReason: String, Codable, Hashable, Sendable {
    case checkmate
    case stalemate
    case insufficientMaterial
    case fiftyMoveRule
    case threefoldRepetition
    case resignation
    case drawAgreement
    case timeout
    case timeoutInsufficientMaterial
}

public enum ChessGameOutcome: Codable, Hashable, Sendable {
    case ongoing
    case win(winner: ChessColor, reason: ChessTerminationReason)
    case draw(reason: ChessTerminationReason)

    public var isFinished: Bool {
        if case .ongoing = self { return false }
        return true
    }

    public func score(for color: ChessColor) -> Double? {
        switch self {
        case .ongoing: return nil
        case .draw: return 0.5
        case .win(let winner, _): return winner == color ? 1.0 : 0.0
        }
    }
}

public struct ChessMoveRecord: Codable, Hashable, Sendable {
    public let ply: Int
    public let move: ChessMove
    public let san: String
    public let fenAfter: String
    public let capturedPiece: ChessPiece?
}

public struct ChessGameState: Codable, Hashable, Sendable {
    public var board: [ChessPiece?]
    public var activeColor: ChessColor
    public var castlingRights: CastlingRights
    public var enPassantTarget: ChessSquare?
    public var halfMoveClock: Int
    public var fullMoveNumber: Int
    public var moveHistory: [ChessMoveRecord]
    public var positionCounts: [String: Int]
    public var outcome: ChessGameOutcome

    public static let initialFEN = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"

    public init() {
        self = ChessGameState.fromFEN(ChessGameState.initialFEN)!
    }

    public init(
        board: [ChessPiece?],
        activeColor: ChessColor,
        castlingRights: CastlingRights,
        enPassantTarget: ChessSquare?,
        halfMoveClock: Int,
        fullMoveNumber: Int,
        moveHistory: [ChessMoveRecord] = [],
        positionCounts: [String: Int] = [:],
        outcome: ChessGameOutcome = .ongoing
    ) {
        self.board = board
        self.activeColor = activeColor
        self.castlingRights = castlingRights
        self.enPassantTarget = enPassantTarget
        self.halfMoveClock = halfMoveClock
        self.fullMoveNumber = fullMoveNumber
        self.moveHistory = moveHistory
        self.positionCounts = positionCounts
        self.outcome = outcome
        if self.positionCounts.isEmpty {
            let key = self.repetitionKey()
            self.positionCounts[key] = 1
        }
    }

    public func piece(at square: ChessSquare) -> ChessPiece? {
        board[square.index]
    }

    public mutating func setPiece(_ piece: ChessPiece?, at square: ChessSquare) {
        board[square.index] = piece
    }

    public func fenBoardAndState() -> String {
        var rows: [String] = []
        for r in stride(from: 7, through: 0, by: -1) {
            var row = ""
            var empty = 0
            for f in 0..<8 {
                if let p = board[r * 8 + f] {
                    if empty > 0 { row.append("\(empty)"); empty = 0 }
                    row.append(p.fenChar)
                } else {
                    empty += 1
                }
            }
            if empty > 0 { row.append("\(empty)") }
            rows.append(row)
        }
        let ep = enPassantTarget?.algebraic ?? "-"
        return "\(rows.joined(separator: "/")) \(activeColor.rawValue) \(castlingRights.fenString) \(ep)"
    }

    /// Position key for threefold repetition: only includes en-passant target
    /// when a legal en-passant capture actually exists for `activeColor`.
    public func repetitionKey() -> String {
        var rows: [String] = []
        for r in stride(from: 7, through: 0, by: -1) {
            var row = ""
            var empty = 0
            for f in 0..<8 {
                if let p = board[r * 8 + f] {
                    if empty > 0 { row.append("\(empty)"); empty = 0 }
                    row.append(p.fenChar)
                } else {
                    empty += 1
                }
            }
            if empty > 0 { row.append("\(empty)") }
            rows.append(row)
        }
        let effectiveEP: String
        if let ep = enPassantTarget, hasLegalEnPassantCapture(target: ep) {
            effectiveEP = ep.algebraic
        } else {
            effectiveEP = "-"
        }
        return "\(rows.joined(separator: "/")) \(activeColor.rawValue) \(castlingRights.fenString) \(effectiveEP)"
    }

    private func hasLegalEnPassantCapture(target: ChessSquare) -> Bool {
        let pawnRank = activeColor == .white ? target.rank - 1 : target.rank + 1
        guard (0..<8).contains(pawnRank) else { return false }
        for df in [-1, 1] {
            let pf = target.file + df
            guard (0..<8).contains(pf) else { continue }
            let from = ChessSquare(uncheckedFile: pf, rank: pawnRank)
            if let p = piece(at: from), p.color == activeColor, p.type == .pawn {
                let move = ChessMove(from: from, to: target)
                if !leavesKingInCheck(after: move, mover: activeColor) {
                    return true
                }
            }
        }
        return false
    }

    public func toFEN() -> String {
        "\(fenBoardAndState()) \(halfMoveClock) \(fullMoveNumber)"
    }

    public static func fromFEN(_ fen: String) -> ChessGameState? {
        let parts = fen.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard parts.count >= 4 else { return nil }
        let rows = parts[0].split(separator: "/")
        guard rows.count == 8 else { return nil }
        var board = [ChessPiece?](repeating: nil, count: 64)
        for (rowIdx, rowStr) in rows.enumerated() {
            let rank = 7 - rowIdx
            var file = 0
            for ch in rowStr {
                if let digit = ch.wholeNumberValue {
                    file += digit
                } else if let piece = ChessPiece.fromFEN(ch) {
                    guard file < 8 else { return nil }
                    board[rank * 8 + file] = piece
                    file += 1
                } else {
                    return nil
                }
            }
            guard file == 8 else { return nil }
        }
        guard let color = ChessColor(rawValue: String(parts[1])) else { return nil }
        let castling = CastlingRights.fromFEN(String(parts[2]))
        let epStr = String(parts[3])
        let ep = epStr == "-" ? nil : ChessSquare(algebraic: epStr)
        let half = parts.count >= 5 ? (Int(parts[4]) ?? 0) : 0
        let full = parts.count >= 6 ? (Int(parts[5]) ?? 1) : 1
        return ChessGameState(
            board: board,
            activeColor: color,
            castlingRights: castling,
            enPassantTarget: ep,
            halfMoveClock: half,
            fullMoveNumber: full
        )
    }

    public func kingSquare(for color: ChessColor) -> ChessSquare? {
        for idx in 0..<64 {
            if let p = board[idx], p.color == color, p.type == .king {
                return ChessSquare(uncheckedFile: idx % 8, rank: idx / 8)
            }
        }
        return nil
    }

    public func isSquareAttacked(_ target: ChessSquare, by attacker: ChessColor) -> Bool {
        // Pawn attacks
        let pawnRank = attacker == .white ? target.rank - 1 : target.rank + 1
        if (0..<8).contains(pawnRank) {
            for df in [-1, 1] {
                let pf = target.file + df
                if (0..<8).contains(pf),
                   let p = board[pawnRank * 8 + pf],
                   p.color == attacker, p.type == .pawn {
                    return true
                }
            }
        }

        // Knight attacks
        let knightOffsets = [(-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1)]
        for (df, dr) in knightOffsets {
            let nf = target.file + df
            let nr = target.rank + dr
            if (0..<8).contains(nf), (0..<8).contains(nr),
               let p = board[nr * 8 + nf],
               p.color == attacker, p.type == .knight {
                return true
            }
        }

        // King attacks
        for df in -1...1 {
            for dr in -1...1 where !(df == 0 && dr == 0) {
                let kf = target.file + df
                let kr = target.rank + dr
                if (0..<8).contains(kf), (0..<8).contains(kr),
                   let p = board[kr * 8 + kf],
                   p.color == attacker, p.type == .king {
                    return true
                }
            }
        }

        // Orthogonal rays (Rook / Queen)
        let ortho = [(1, 0), (-1, 0), (0, 1), (0, -1)]
        for (df, dr) in ortho {
            var f = target.file + df
            var r = target.rank + dr
            while (0..<8).contains(f), (0..<8).contains(r) {
                if let p = board[r * 8 + f] {
                    if p.color == attacker && (p.type == .rook || p.type == .queen) {
                        return true
                    }
                    break
                }
                f += df
                r += dr
            }
        }

        // Diagonal rays (Bishop / Queen)
        let diag = [(1, 1), (1, -1), (-1, 1), (-1, -1)]
        for (df, dr) in diag {
            var f = target.file + df
            var r = target.rank + dr
            while (0..<8).contains(f), (0..<8).contains(r) {
                if let p = board[r * 8 + f] {
                    if p.color == attacker && (p.type == .bishop || p.type == .queen) {
                        return true
                    }
                    break
                }
                f += df
                r += dr
            }
        }

        return false
    }

    public func isInCheck(_ color: ChessColor) -> Bool {
        guard let king = kingSquare(for: color) else { return false }
        return isSquareAttacked(king, by: color.opposite)
    }

    public func legalMoves() -> [ChessMove] {
        guard !outcome.isFinished else { return [] }
        var moves: [ChessMove] = []
        for idx in 0..<64 {
            guard let piece = board[idx], piece.color == activeColor else { continue }
            let from = ChessSquare(uncheckedFile: idx % 8, rank: idx / 8)
            let pseudo = pseudoLegalMoves(from: from, piece: piece)
            for move in pseudo {
                if !leavesKingInCheck(after: move, mover: activeColor) {
                    moves.append(move)
                }
            }
        }
        return moves
    }

    public func legalMoves(from square: ChessSquare) -> [ChessMove] {
        guard !outcome.isFinished,
              let piece = piece(at: square),
              piece.color == activeColor else { return [] }
        return pseudoLegalMoves(from: square, piece: piece).filter {
            !leavesKingInCheck(after: $0, mover: activeColor)
        }
    }

    private func pseudoLegalMoves(from: ChessSquare, piece: ChessPiece) -> [ChessMove] {
        var result: [ChessMove] = []
        switch piece.type {
        case .pawn:
            let dir = piece.color == .white ? 1 : -1
            let startRank = piece.color == .white ? 1 : 6
            let promoRank = piece.color == .white ? 7 : 0
            if let one = ChessSquare(file: from.file, rank: from.rank + dir), self.piece(at: one) == nil {
                if one.rank == promoRank {
                    for promo in ChessPieceType.promotionChoices {
                        result.append(ChessMove(from: from, to: one, promotion: promo))
                    }
                } else {
                    result.append(ChessMove(from: from, to: one))
                    if from.rank == startRank,
                       let two = ChessSquare(file: from.file, rank: from.rank + 2 * dir),
                       self.piece(at: two) == nil {
                        result.append(ChessMove(from: from, to: two))
                    }
                }
            }
            for df in [-1, 1] {
                guard let cap = ChessSquare(file: from.file + df, rank: from.rank + dir) else { continue }
                if let target = self.piece(at: cap), target.color != piece.color {
                    if cap.rank == promoRank {
                        for promo in ChessPieceType.promotionChoices {
                            result.append(ChessMove(from: from, to: cap, promotion: promo))
                        }
                    } else {
                        result.append(ChessMove(from: from, to: cap))
                    }
                } else if let ep = enPassantTarget, ep == cap {
                    result.append(ChessMove(from: from, to: cap))
                }
            }

        case .knight:
            let offsets = [(-2, -1), (-2, 1), (-1, -2), (-1, 2), (1, -2), (1, 2), (2, -1), (2, 1)]
            for (df, dr) in offsets {
                guard let to = ChessSquare(file: from.file + df, rank: from.rank + dr) else { continue }
                if self.piece(at: to)?.color != piece.color {
                    result.append(ChessMove(from: from, to: to))
                }
            }

        case .bishop:
            appendSlidingMoves(from: from, color: piece.color, dirs: [(1, 1), (1, -1), (-1, 1), (-1, -1)], into: &result)

        case .rook:
            appendSlidingMoves(from: from, color: piece.color, dirs: [(1, 0), (-1, 0), (0, 1), (0, -1)], into: &result)

        case .queen:
            appendSlidingMoves(
                from: from,
                color: piece.color,
                dirs: [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (1, -1), (-1, 1), (-1, -1)],
                into: &result
            )

        case .king:
            for df in -1...1 {
                for dr in -1...1 where !(df == 0 && dr == 0) {
                    guard let to = ChessSquare(file: from.file + df, rank: from.rank + dr) else { continue }
                    if self.piece(at: to)?.color != piece.color {
                        result.append(ChessMove(from: from, to: to))
                    }
                }
            }
            // Castling
            let homeRank = piece.color == .white ? 0 : 7
            if from.file == 4 && from.rank == homeRank && !isInCheck(piece.color) {
                let canKS = piece.color == .white ? castlingRights.whiteKingside : castlingRights.blackKingside
                if canKS {
                    let f1 = ChessSquare(uncheckedFile: 5, rank: homeRank)
                    let g1 = ChessSquare(uncheckedFile: 6, rank: homeRank)
                    let h1 = ChessSquare(uncheckedFile: 7, rank: homeRank)
                    if self.piece(at: f1) == nil,
                       self.piece(at: g1) == nil,
                       self.piece(at: h1) == ChessPiece(color: piece.color, type: .rook),
                       !isSquareAttacked(f1, by: piece.color.opposite),
                       !isSquareAttacked(g1, by: piece.color.opposite) {
                        result.append(ChessMove(from: from, to: g1))
                    }
                }
                let canQS = piece.color == .white ? castlingRights.whiteQueenside : castlingRights.blackQueenside
                if canQS {
                    let d1 = ChessSquare(uncheckedFile: 3, rank: homeRank)
                    let c1 = ChessSquare(uncheckedFile: 2, rank: homeRank)
                    let b1 = ChessSquare(uncheckedFile: 1, rank: homeRank)
                    let a1 = ChessSquare(uncheckedFile: 0, rank: homeRank)
                    if self.piece(at: d1) == nil,
                       self.piece(at: c1) == nil,
                       self.piece(at: b1) == nil,
                       self.piece(at: a1) == ChessPiece(color: piece.color, type: .rook),
                       !isSquareAttacked(d1, by: piece.color.opposite),
                       !isSquareAttacked(c1, by: piece.color.opposite) {
                        result.append(ChessMove(from: from, to: c1))
                    }
                }
            }
        }
        return result
    }

    private func appendSlidingMoves(
        from: ChessSquare,
        color: ChessColor,
        dirs: [(Int, Int)],
        into result: inout [ChessMove]
    ) {
        for (df, dr) in dirs {
            var f = from.file + df
            var r = from.rank + dr
            while (0..<8).contains(f), (0..<8).contains(r) {
                let to = ChessSquare(uncheckedFile: f, rank: r)
                if let target = self.piece(at: to) {
                    if target.color != color {
                        result.append(ChessMove(from: from, to: to))
                    }
                    break
                } else {
                    result.append(ChessMove(from: from, to: to))
                }
                f += df
                r += dr
            }
        }
    }

    private func leavesKingInCheck(after move: ChessMove, mover: ChessColor) -> Bool {
        var copy = self
        copy.applyBoardChangeOnly(move)
        return copy.isInCheck(mover)
    }

    @discardableResult
    private mutating func applyBoardChangeOnly(_ move: ChessMove) -> ChessPiece? {
        guard let moving = piece(at: move.from) else { return nil }
        var captured = piece(at: move.to)

        // En passant capture
        if moving.type == .pawn, let ep = enPassantTarget, move.to == ep, captured == nil {
            let capRank = moving.color == .white ? move.to.rank - 1 : move.to.rank + 1
            let capSq = ChessSquare(uncheckedFile: move.to.file, rank: capRank)
            captured = piece(at: capSq)
            setPiece(nil, at: capSq)
        }

        // Castling rook move
        if moving.type == .king && abs(move.to.file - move.from.file) == 2 {
            let rank = move.from.rank
            if move.to.file == 6 {
                let rookFrom = ChessSquare(uncheckedFile: 7, rank: rank)
                let rookTo = ChessSquare(uncheckedFile: 5, rank: rank)
                setPiece(piece(at: rookFrom), at: rookTo)
                setPiece(nil, at: rookFrom)
            } else if move.to.file == 2 {
                let rookFrom = ChessSquare(uncheckedFile: 0, rank: rank)
                let rookTo = ChessSquare(uncheckedFile: 3, rank: rank)
                setPiece(piece(at: rookFrom), at: rookTo)
                setPiece(nil, at: rookFrom)
            }
        }

        setPiece(nil, at: move.from)
        let placed = ChessPiece(color: moving.color, type: move.promotion ?? moving.type)
        setPiece(placed, at: move.to)
        return captured
    }

    /// Applies a legal move, returning the updated state or nil if illegal.
    public func applying(_ move: ChessMove) -> ChessGameState? {
        guard !outcome.isFinished else { return nil }
        let allLegal = legalMoves()
        guard allLegal.contains(move), let moving = piece(at: move.from) else { return nil }

        let sanBase = formatSANBase(move: move, moving: moving, allLegal: allLegal)
        var next = self
        let captured = next.applyBoardChangeOnly(move)

        // Update castling rights
        if moving.type == .king {
            if moving.color == .white {
                next.castlingRights.whiteKingside = false
                next.castlingRights.whiteQueenside = false
            } else {
                next.castlingRights.blackKingside = false
                next.castlingRights.blackQueenside = false
            }
        }
        let revokeRook: (ChessSquare) -> Void = { sq in
            if sq.file == 0 && sq.rank == 0 { next.castlingRights.whiteQueenside = false }
            if sq.file == 7 && sq.rank == 0 { next.castlingRights.whiteKingside = false }
            if sq.file == 0 && sq.rank == 7 { next.castlingRights.blackQueenside = false }
            if sq.file == 7 && sq.rank == 7 { next.castlingRights.blackKingside = false }
        }
        revokeRook(move.from)
        revokeRook(move.to)

        // Update en passant target
        if moving.type == .pawn && abs(move.to.rank - move.from.rank) == 2 {
            let midRank = (move.from.rank + move.to.rank) / 2
            next.enPassantTarget = ChessSquare(uncheckedFile: move.from.file, rank: midRank)
        } else {
            next.enPassantTarget = nil
        }

        // Update clocks
        if moving.type == .pawn || captured != nil {
            next.halfMoveClock = 0
        } else {
            next.halfMoveClock += 1
        }
        if activeColor == .black {
            next.fullMoveNumber += 1
        }
        next.activeColor = activeColor.opposite

        // Repetition tracking
        let key = next.repetitionKey()
        next.positionCounts[key, default: 0] += 1

        // Evaluate termination
        let opponentMoves = next.legalMoves()
        let opponentInCheck = next.isInCheck(next.activeColor)
        var suffix = ""
        if opponentMoves.isEmpty {
            if opponentInCheck {
                next.outcome = .win(winner: activeColor, reason: .checkmate)
                suffix = "#"
            } else {
                next.outcome = .draw(reason: .stalemate)
            }
        } else {
            if opponentInCheck { suffix = "+" }
            if next.isInsufficientMaterial() {
                next.outcome = .draw(reason: .insufficientMaterial)
            } else if next.halfMoveClock >= 100 {
                next.outcome = .draw(reason: .fiftyMoveRule)
            } else if (next.positionCounts[key] ?? 0) >= 3 {
                next.outcome = .draw(reason: .threefoldRepetition)
            }
        }

        let record = ChessMoveRecord(
            ply: moveHistory.count + 1,
            move: move,
            san: sanBase + suffix,
            fenAfter: next.toFEN(),
            capturedPiece: captured
        )
        next.moveHistory.append(record)
        return next
    }

    private func formatSANBase(move: ChessMove, moving: ChessPiece, allLegal: [ChessMove]) -> String {
        if moving.type == .king && abs(move.to.file - move.from.file) == 2 {
            return move.to.file == 6 ? "O-O" : "O-O-O"
        }
        let isEnPassant = moving.type == .pawn && enPassantTarget == move.to && piece(at: move.to) == nil
        let isCapture = piece(at: move.to) != nil || isEnPassant
        var s = ""
        if moving.type == .pawn {
            if isCapture {
                s.append(move.from.algebraic.first!)
                s.append("x")
            }
            s.append(move.to.algebraic)
            if let promo = move.promotion {
                s.append("=\(promo.sanLetter)")
            }
        } else {
            s.append(moving.type.sanLetter)
            let ambiguous = allLegal.filter { other in
                other.from != move.from
                    && other.to == move.to
                    && piece(at: other.from)?.type == moving.type
            }
            if !ambiguous.isEmpty {
                let sameFile = ambiguous.contains { $0.from.file == move.from.file }
                let sameRank = ambiguous.contains { $0.from.rank == move.from.rank }
                if !sameFile {
                    s.append(move.from.algebraic.first!)
                } else if !sameRank {
                    s.append(move.from.algebraic.last!)
                } else {
                    s.append(move.from.algebraic)
                }
            }
            if isCapture { s.append("x") }
            s.append(move.to.algebraic)
        }
        return s
    }

    public func isInsufficientMaterial() -> Bool {
        var whiteMinors: [(ChessPieceType, Bool)] = []
        var blackMinors: [(ChessPieceType, Bool)] = []
        for idx in 0..<64 {
            guard let p = board[idx], p.type != .king else { continue }
            switch p.type {
            case .pawn, .rook, .queen:
                return false
            case .bishop, .knight:
                let sq = ChessSquare(uncheckedFile: idx % 8, rank: idx / 8)
                if p.color == .white {
                    whiteMinors.append((p.type, sq.isLightSquare))
                } else {
                    blackMinors.append((p.type, sq.isLightSquare))
                }
            case .king:
                break
            }
        }
        let allMinors = whiteMinors + blackMinors
        if allMinors.count <= 1 { return true }
        // Any number of bishops across both sides on the exact same square color (and no knights) is a dead position.
        if allMinors.allSatisfy({ $0.0 == .bishop }) && Set(allMinors.map(\.1)).count == 1 {
            return true
        }
        return false
    }

    /// FIDE timeout rule: a flag fall is a draw only if the opponent cannot
    /// checkmate by any series of legal moves (considering both sides' pieces).
    public func hasMatingMaterial(for winner: ChessColor) -> Bool {
        let loser = winner.opposite
        var winnerBishops: [Bool] = []
        var winnerKnights = 0
        var loserHasKnightSupport = false // pawn, knight, bishop, or rook (not queen)
        var loserHasBishopSupport = false // pawn or knight (not rook or queen)
        var loserBishops: [Bool] = []

        for idx in 0..<64 {
            guard let p = board[idx], p.type != .king else { continue }
            let isLight = ChessSquare(uncheckedFile: idx % 8, rank: idx / 8).isLightSquare
            if p.color == winner {
                switch p.type {
                case .pawn, .rook, .queen:
                    return true
                case .bishop:
                    winnerBishops.append(isLight)
                case .knight:
                    winnerKnights += 1
                case .king:
                    break
                }
            } else if p.color == loser {
                switch p.type {
                case .pawn, .knight:
                    loserHasKnightSupport = true
                    loserHasBishopSupport = true
                case .bishop:
                    loserHasKnightSupport = true
                    loserBishops.append(isLight)
                case .rook:
                    loserHasKnightSupport = true
                case .queen, .king:
                    break
                }
            }
        }

        if winnerKnights + winnerBishops.count == 0 {
            return false
        }
        if winnerKnights >= 2 || (winnerKnights >= 1 && !winnerBishops.isEmpty) {
            return true
        }
        if winnerBishops.count >= 2 && Set(winnerBishops).count >= 2 {
            return true
        }
        if winnerKnights == 1 {
            // A lone knight can mate against P/N/B/R (not lone K or K+Q).
            return loserHasKnightSupport
        }
        if let bishopColor = winnerBishops.first {
            // A bishop (or same-colored bishops) can mate against P/N or an opposite-colored bishop
            // (not lone K, K+R, K+Q, or K+same-color B).
            if loserHasBishopSupport { return true }
            return loserBishops.contains { $0 != bishopColor }
        }
        return false
    }

    public func resigned(by loser: ChessColor) -> ChessGameState {
        guard !outcome.isFinished else { return self }
        var copy = self
        let winner = loser.opposite
        if copy.hasMatingMaterial(for: winner) {
            copy.outcome = .win(winner: winner, reason: .resignation)
        } else {
            copy.outcome = .draw(reason: .insufficientMaterial)
        }
        return copy
    }

    public func agreedDraw() -> ChessGameState {
        guard !outcome.isFinished else { return self }
        var copy = self
        copy.outcome = .draw(reason: .drawAgreement)
        return copy
    }

    public func timedOut(loser: ChessColor) -> ChessGameState {
        guard !outcome.isFinished else { return self }
        var copy = self
        let winner = loser.opposite
        if copy.hasMatingMaterial(for: winner) {
            copy.outcome = .win(winner: winner, reason: .timeout)
        } else {
            copy.outcome = .draw(reason: .timeoutInsufficientMaterial)
        }
        return copy
    }

    /// Returns captured pieces taken BY `color`, sorted high-to-low value.
    public func capturedPieces(by color: ChessColor) -> [ChessPiece] {
        moveHistory.compactMap { rec -> ChessPiece? in
            guard let cap = rec.capturedPiece, cap.color != color else { return nil }
            return cap
        }.sorted { $0.type.materialValue > $1.type.materialValue }
    }

    /// Positive means `color` is ahead in material.
    public func materialAdvantage(for color: ChessColor) -> Int {
        var whiteScore = 0
        var blackScore = 0
        for p in board {
            guard let p else { continue }
            if p.color == .white { whiteScore += p.type.materialValue }
            else { blackScore += p.type.materialValue }
        }
        return color == .white ? (whiteScore - blackScore) : (blackScore - whiteScore)
    }
}

// MARK: - Offline Computer Opponent

public enum ChessAIDifficulty: String, CaseIterable, Codable, Sendable {
    case beginner = "Beginner"
    case intermediate = "Intermediate"
    case advanced = "Advanced"

    public var displayRating: Int {
        switch self {
        case .beginner: return 800
        case .intermediate: return 1300
        case .advanced: return 1750
        }
    }

    var searchDepth: Int {
        switch self {
        case .beginner: return 1
        case .intermediate: return 2
        case .advanced: return 3
        }
    }
}

enum ChessAI {
    static func bestMove(in state: ChessGameState, difficulty: ChessAIDifficulty) -> ChessMove? {
        let moves = state.legalMoves()
        guard !moves.isEmpty else { return nil }
        if difficulty == .beginner && moves.count > 1 && Int.random(in: 0..<3) == 0 {
            return moves.randomElement()
        }

        let maximizing = state.activeColor == .white
        var bestMove = moves[0]
        var bestScore = maximizing ? Int.min : Int.max
        var alpha = Int.min + 1
        var beta = Int.max - 1

        let ordered = orderMoves(moves, in: state)
        for move in ordered {
            guard let next = state.applying(move) else { continue }
            let score = minimax(
                state: next,
                depth: difficulty.searchDepth - 1,
                alpha: alpha,
                beta: beta,
                maximizing: !maximizing
            )
            if maximizing {
                if score > bestScore {
                    bestScore = score
                    bestMove = move
                }
                alpha = max(alpha, bestScore)
            } else {
                if score < bestScore {
                    bestScore = score
                    bestMove = move
                }
                beta = min(beta, bestScore)
            }
        }
        return bestMove
    }

    private static func orderMoves(_ moves: [ChessMove], in state: ChessGameState) -> [ChessMove] {
        moves.sorted { a, b in
            let aCap = state.piece(at: a.to)?.type.materialValue ?? 0
            let bCap = state.piece(at: b.to)?.type.materialValue ?? 0
            if aCap != bCap { return aCap > bCap }
            let aPromo = a.promotion != nil ? 1 : 0
            let bPromo = b.promotion != nil ? 1 : 0
            return aPromo > bPromo
        }
    }

    private static func minimax(
        state: ChessGameState,
        depth: Int,
        alpha: Int,
        beta: Int,
        maximizing: Bool
    ) -> Int {
        switch state.outcome {
        case .win(let winner, _):
            return winner == .white ? (100_000 + depth) : (-100_000 - depth)
        case .draw:
            return 0
        case .ongoing:
            break
        }
        if depth <= 0 {
            return evaluate(state)
        }
        let moves = orderMoves(state.legalMoves(), in: state)
        var a = alpha
        var b = beta
        if maximizing {
            var value = Int.min + 1
            for move in moves {
                guard let next = state.applying(move) else { continue }
                value = max(value, minimax(state: next, depth: depth - 1, alpha: a, beta: b, maximizing: false))
                a = max(a, value)
                if a >= b { break }
            }
            return value
        } else {
            var value = Int.max - 1
            for move in moves {
                guard let next = state.applying(move) else { continue }
                value = min(value, minimax(state: next, depth: depth - 1, alpha: a, beta: b, maximizing: true))
                b = min(b, value)
                if b <= a { break }
            }
            return value
        }
    }

    private static func evaluate(_ state: ChessGameState) -> Int {
        var score = 0
        for idx in 0..<64 {
            guard let p = state.board[idx] else { continue }
            let file = idx % 8
            let rank = idx / 8
            let base = p.type.materialValue * 100
            let centerBonus = (file >= 2 && file <= 5 && rank >= 2 && rank <= 5) ? 15 : 0
            let pieceScore = base + centerBonus
            score += (p.color == .white ? pieceScore : -pieceScore)
        }
        return score
    }
}
