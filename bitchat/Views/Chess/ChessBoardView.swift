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

                                // Piece glyph with crisp Staunton vector silhouette
                                if let piece {
                                    ChessPieceGlyph(piece: piece, size: cell * 0.84)
                                        .scaleEffect(isSelected ? 1.09 : 1.0)
                                        .animation(.spring(response: 0.2, dampingFraction: 0.72), value: isSelected)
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
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.35), radius: 8, x: 0, y: 4)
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

    var body: some View {
        let isWhite = piece.color == .white
        let fill = isWhite ? Color(white: 0.98) : Color(red: 0.13, green: 0.13, blue: 0.14)
        let stroke = isWhite ? Color(red: 0.14, green: 0.14, blue: 0.15) : Color(white: 0.88).opacity(0.75)
        let detail = isWhite ? Color(red: 0.18, green: 0.18, blue: 0.20) : Color(white: 0.85).opacity(0.6)

        Canvas { ctx, canvasSize in
            let s = min(canvasSize.width, canvasSize.height)
            let ox = (canvasSize.width - s) / 2
            let oy = (canvasSize.height - s) / 2
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * s, y: oy + y * s)
            }
            let lineW = max(1.1, s * 0.042)

            var bodyPath = Path()
            var detailPath = Path()

            switch piece.type {
            case .pawn:
                // Pedestal base
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.20 * s, y: oy + 0.78 * s, width: 0.60 * s, height: 0.12 * s), cornerSize: CGSize(width: s * 0.05, height: s * 0.05))
                // Stem
                bodyPath.move(to: pt(0.28, 0.78))
                bodyPath.addQuadCurve(to: pt(0.40, 0.44), control: pt(0.36, 0.60))
                bodyPath.addLine(to: pt(0.60, 0.44))
                bodyPath.addQuadCurve(to: pt(0.72, 0.78), control: pt(0.64, 0.60))
                bodyPath.closeSubpath()
                // Collar
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.34 * s, y: oy + 0.40 * s, width: 0.32 * s, height: 0.07 * s), cornerSize: CGSize(width: s * 0.03, height: s * 0.03))
                // Head
                bodyPath.addEllipse(in: CGRect(x: ox + 0.34 * s, y: oy + 0.14 * s, width: 0.32 * s, height: 0.30 * s))

            case .rook:
                // Base
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.17 * s, y: oy + 0.78 * s, width: 0.66 * s, height: 0.12 * s), cornerSize: CGSize(width: s * 0.04, height: s * 0.04))
                // Tower body
                bodyPath.move(to: pt(0.24, 0.78))
                bodyPath.addLine(to: pt(0.29, 0.36))
                bodyPath.addLine(to: pt(0.71, 0.36))
                bodyPath.addLine(to: pt(0.76, 0.78))
                bodyPath.closeSubpath()
                // Battlements
                bodyPath.move(to: pt(0.21, 0.36))
                bodyPath.addLine(to: pt(0.21, 0.14))
                bodyPath.addLine(to: pt(0.35, 0.14))
                bodyPath.addLine(to: pt(0.35, 0.24))
                bodyPath.addLine(to: pt(0.43, 0.24))
                bodyPath.addLine(to: pt(0.43, 0.14))
                bodyPath.addLine(to: pt(0.57, 0.14))
                bodyPath.addLine(to: pt(0.57, 0.24))
                bodyPath.addLine(to: pt(0.65, 0.24))
                bodyPath.addLine(to: pt(0.65, 0.14))
                bodyPath.addLine(to: pt(0.79, 0.14))
                bodyPath.addLine(to: pt(0.79, 0.36))
                bodyPath.closeSubpath()
                detailPath.move(to: pt(0.29, 0.42))
                detailPath.addLine(to: pt(0.71, 0.42))

            case .knight:
                // Base
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.18 * s, y: oy + 0.78 * s, width: 0.64 * s, height: 0.12 * s), cornerSize: CGSize(width: s * 0.04, height: s * 0.04))
                // Horse silhouette
                bodyPath.move(to: pt(0.25, 0.78))
                bodyPath.addQuadCurve(to: pt(0.36, 0.46), control: pt(0.26, 0.60))
                bodyPath.addLine(to: pt(0.22, 0.50))
                bodyPath.addQuadCurve(to: pt(0.18, 0.38), control: pt(0.16, 0.46))
                bodyPath.addLine(to: pt(0.34, 0.22))
                bodyPath.addLine(to: pt(0.36, 0.12))
                bodyPath.addLine(to: pt(0.48, 0.18))
                bodyPath.addQuadCurve(to: pt(0.76, 0.48), control: pt(0.74, 0.22))
                bodyPath.addQuadCurve(to: pt(0.74, 0.78), control: pt(0.78, 0.64))
                bodyPath.closeSubpath()
                // Eye dot
                detailPath.addEllipse(in: CGRect(x: ox + 0.34 * s, y: oy + 0.27 * s, width: 0.06 * s, height: 0.06 * s))

            case .bishop:
                // Base
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.18 * s, y: oy + 0.78 * s, width: 0.64 * s, height: 0.12 * s), cornerSize: CGSize(width: s * 0.04, height: s * 0.04))
                // Mitre body
                bodyPath.move(to: pt(0.28, 0.78))
                bodyPath.addQuadCurve(to: pt(0.34, 0.48), control: pt(0.32, 0.62))
                bodyPath.addQuadCurve(to: pt(0.50, 0.18), control: pt(0.28, 0.30))
                bodyPath.addQuadCurve(to: pt(0.66, 0.48), control: pt(0.72, 0.30))
                bodyPath.addQuadCurve(to: pt(0.72, 0.78), control: pt(0.68, 0.62))
                bodyPath.closeSubpath()
                // Top finial
                bodyPath.addEllipse(in: CGRect(x: ox + 0.44 * s, y: oy + 0.09 * s, width: 0.12 * s, height: 0.12 * s))
                // Mitre slash
                detailPath.move(to: pt(0.42, 0.38))
                detailPath.addLine(to: pt(0.58, 0.28))

            case .queen:
                // Base
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.16 * s, y: oy + 0.78 * s, width: 0.68 * s, height: 0.12 * s), cornerSize: CGSize(width: s * 0.04, height: s * 0.04))
                // Crown
                bodyPath.move(to: pt(0.23, 0.78))
                bodyPath.addLine(to: pt(0.16, 0.28))
                bodyPath.addLine(to: pt(0.34, 0.50))
                bodyPath.addLine(to: pt(0.38, 0.20))
                bodyPath.addLine(to: pt(0.50, 0.46))
                bodyPath.addLine(to: pt(0.62, 0.20))
                bodyPath.addLine(to: pt(0.66, 0.50))
                bodyPath.addLine(to: pt(0.84, 0.28))
                bodyPath.addLine(to: pt(0.77, 0.78))
                bodyPath.closeSubpath()
                // Crown pearls
                for px in [0.16, 0.38, 0.62, 0.84] as [CGFloat] {
                    let py: CGFloat = (px == 0.38 || px == 0.62) ? 0.15 : 0.23
                    bodyPath.addEllipse(in: CGRect(x: ox + (px - 0.05) * s, y: oy + (py - 0.05) * s, width: 0.10 * s, height: 0.10 * s))
                }
                detailPath.move(to: pt(0.26, 0.68))
                detailPath.addLine(to: pt(0.74, 0.68))

            case .king:
                // Base
                bodyPath.addRoundedRect(in: CGRect(x: ox + 0.16 * s, y: oy + 0.78 * s, width: 0.68 * s, height: 0.12 * s), cornerSize: CGSize(width: s * 0.04, height: s * 0.04))
                // Cross
                bodyPath.addRect(CGRect(x: ox + 0.46 * s, y: oy + 0.08 * s, width: 0.08 * s, height: 0.22 * s))
                bodyPath.addRect(CGRect(x: ox + 0.39 * s, y: oy + 0.14 * s, width: 0.22 * s, height: 0.07 * s))
                // Crown lobes
                bodyPath.move(to: pt(0.23, 0.78))
                bodyPath.addQuadCurve(to: pt(0.20, 0.40), control: pt(0.16, 0.58))
                bodyPath.addQuadCurve(to: pt(0.50, 0.32), control: pt(0.28, 0.26))
                bodyPath.addQuadCurve(to: pt(0.80, 0.40), control: pt(0.72, 0.26))
                bodyPath.addQuadCurve(to: pt(0.77, 0.78), control: pt(0.84, 0.58))
                bodyPath.closeSubpath()
                detailPath.move(to: pt(0.26, 0.68))
                detailPath.addLine(to: pt(0.74, 0.68))
            }

            ctx.fill(bodyPath, with: .color(fill))
            ctx.stroke(bodyPath, with: .color(stroke), style: StrokeStyle(lineWidth: lineW, lineCap: .round, lineJoin: .round))
            if !detailPath.isEmpty {
                ctx.stroke(detailPath, with: .color(detail), style: StrokeStyle(lineWidth: lineW * 0.9, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(0.32), radius: 1.4, x: 0, y: 1.2)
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
