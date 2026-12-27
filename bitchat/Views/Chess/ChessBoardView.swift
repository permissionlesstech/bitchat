//
// ChessBoardView.swift
// bitchat
//
// Chess.com-inspired interactive 8x8 chessboard with classic green/cream
// squares, coordinates, last-move highlight, legal-move dots & capture rings,
// king-in-check glow, and crisp high-contrast chess pieces.
//

import SwiftUI

enum ChessTheme {
    static let background = Color(red: 0.118, green: 0.114, blue: 0.106)       // #1E1D1B
    static let surface = Color(red: 0.165, green: 0.157, blue: 0.145)          // #2A2825
    static let surfaceElevated = Color(red: 0.212, green: 0.204, blue: 0.192)  // #363431
    static let primaryGreen = Color(red: 0.506, green: 0.714, blue: 0.298)     // #81B64C
    static let primaryGreenDark = Color(red: 0.373, green: 0.545, blue: 0.208) // #5F8B35
    static let lightSquare = Color(red: 0.933, green: 0.933, blue: 0.824)      // #EEEED2
    static let darkSquare = Color(red: 0.463, green: 0.588, blue: 0.337)       // #769656
    static let lastMoveLight = Color(red: 0.961, green: 0.965, blue: 0.510)    // #F5F682
    static let lastMoveDark = Color(red: 0.729, green: 0.792, blue: 0.267)     // #BACA44
    static let selectedSquare = Color(red: 0.965, green: 0.918, blue: 0.353)   // #F6EA5A
    static let checkRed = Color(red: 0.898, green: 0.224, blue: 0.208)         // #E53935
    static let textPrimary = Color.white
    static let textSecondary = Color(white: 0.68)
}

struct ChessBoardView: View {
    let state: ChessGameState
    let perspective: ChessColor
    let isInteractive: Bool
    let selectedSquare: ChessSquare?
    let legalTargets: Set<ChessSquare>
    let lastMove: ChessMove?
    let onTapSquare: (ChessSquare) -> Void

    private var ranks: [Int] {
        perspective == .white ? Array((0..<8).reversed()) : Array(0..<8)
    }

    private var files: [Int] {
        perspective == .white ? Array(0..<8) : Array((0..<8).reversed())
    }

    var body: some View {
        let checkedKingSquare: ChessSquare? = state.isInCheck(state.activeColor)
            ? state.kingSquare(for: state.activeColor)
            : nil

        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let cell = side / 8.0

            VStack(spacing: 0) {
                ForEach(Array(ranks.enumerated()), id: \.offset) { rowIdx, rank in
                    HStack(spacing: 0) {
                        ForEach(Array(files.enumerated()), id: \.offset) { colIdx, file in
                            let sq = ChessSquare(uncheckedFile: file, rank: rank)
                            let piece = state.piece(at: sq)
                            let isSelected = selectedSquare == sq
                            let isLastMove = lastMove?.from == sq || lastMove?.to == sq
                            let isLegalTarget = legalTargets.contains(sq)
                            let isCheck = checkedKingSquare == sq

                            ZStack {
                                squareBackground(
                                    square: sq,
                                    isSelected: isSelected,
                                    isLastMove: isLastMove
                                )

                                if isCheck {
                                    RadialGradient(
                                        colors: [ChessTheme.checkRed.opacity(0.92), ChessTheme.checkRed.opacity(0.0)],
                                        center: .center,
                                        startRadius: cell * 0.08,
                                        endRadius: cell * 0.55
                                    )
                                }

                                // Rank coordinate on left edge
                                if colIdx == 0 {
                                    VStack {
                                        HStack {
                                            Text(verbatim: "\(rank + 1)")
                                                .font(.bitchatSystem(size: max(9, cell * 0.2), weight: .bold))
                                                .foregroundColor(sq.isLightSquare ? ChessTheme.darkSquare : ChessTheme.lightSquare)
                                                .padding(.leading, 2)
                                                .padding(.top, 1)
                                            Spacer()
                                        }
                                        Spacer()
                                    }
                                }

                                // File coordinate on bottom edge
                                if rowIdx == 7 {
                                    VStack {
                                        Spacer()
                                        HStack {
                                            Spacer()
                                            let fChar = Character(UnicodeScalar(97 + file)!)
                                            Text(String(fChar))
                                                .font(.bitchatSystem(size: max(9, cell * 0.2), weight: .bold))
                                                .foregroundColor(sq.isLightSquare ? ChessTheme.darkSquare : ChessTheme.lightSquare)
                                                .padding(.trailing, 2)
                                                .padding(.bottom, 1)
                                        }
                                    }
                                }

                                // Piece glyph with crisp contrast
                                if let piece {
                                    ChessPieceGlyph(piece: piece, size: cell * 0.78)
                                }

                                // Legal move dot or capture ring
                                if isLegalTarget {
                                    if piece != nil {
                                        Circle()
                                            .strokeBorder(Color.black.opacity(0.24), lineWidth: max(3, cell * 0.1))
                                            .padding(cell * 0.04)
                                    } else {
                                        Circle()
                                            .fill(Color.black.opacity(0.22))
                                            .frame(width: cell * 0.3, height: cell * 0.3)
                                    }
                                }
                            }
                            .frame(width: cell, height: cell)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard isInteractive else { return }
                                onTapSquare(sq)
                            }
                        }
                    }
                }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func squareBackground(
        square: ChessSquare,
        isSelected: Bool,
        isLastMove: Bool
    ) -> Color {
        if isSelected {
            return ChessTheme.selectedSquare
        }
        if isLastMove {
            return square.isLightSquare ? ChessTheme.lastMoveLight : ChessTheme.lastMoveDark
        }
        return square.isLightSquare ? ChessTheme.lightSquare : ChessTheme.darkSquare
    }
}

struct ChessPieceGlyph: View {
    let piece: ChessPiece
    let size: CGFloat

    /// Uses solid filled glyphs for both colors so white pieces render bright white
    /// with a dark outline and black pieces render deep charcoal with a subtle highlight.
    private var filledSymbol: String {
        switch piece.type {
        case .king: return "♚"
        case .queen: return "♛"
        case .rook: return "♜"
        case .bishop: return "♝"
        case .knight: return "♞"
        case .pawn: return "♟"
        }
    }

    var body: some View {
        Text(filledSymbol)
            .font(.bitchatSystem(size: size, weight: .regular))
            .foregroundColor(piece.color == .white ? Color(white: 0.98) : Color(white: 0.11))
            .shadow(
                color: piece.color == .white ? Color.black.opacity(0.75) : Color.white.opacity(0.25),
                radius: 0.8,
                x: 0,
                y: 0.8
            )
            .minimumScaleFactor(0.5)
    }
}

/// Compact non-interactive mini-board preview for the Lobby Active Games carousel.
struct ChessMiniBoardView: View {
    let state: ChessGameState
    let perspective: ChessColor

    var body: some View {
        ChessBoardView(
            state: state,
            perspective: perspective,
            isInteractive: false,
            selectedSquare: nil,
            legalTargets: [],
            lastMove: state.moveHistory.last?.move,
            onTapSquare: { _ in }
        )
        .allowsHitTesting(false)
    }
}
