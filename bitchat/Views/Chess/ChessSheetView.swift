//
// ChessSheetView.swift
// bitchat
//
// Chess.com-inspired Lobby & Active Match UI for BLE mesh & offline chess,
// complete with FIDE Elo ratings, time controls, move history replay,
// pawn promotion picker, draw offers, resignation, and offline AI.
//

import SwiftUI

struct ChessSheetView: View {
    let peerKey: String
    let opponentName: String
    let localNickname: String
    var manager: ChessSessionManager = .shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTimeControl: ChessTimeControl = .defaultRapid
    @State private var selectedColorPref: ChessColorPreference = .random
    @State private var selectedDifficulty: ChessAIDifficulty = .intermediate
    @State private var showDifficultyPicker = false
    @State private var openMatchID: String?

    var body: some View {
        ZStack {
            ChessTheme.background.ignoresSafeArea()

            if let matchID = openMatchID, let session = manager.matches[matchID] {
                ChessMatchView(
                    session: session,
                    localNickname: localNickname,
                    manager: manager,
                    onOpenMatch: { openMatchID = $0 },
                    onBackToLobby: { openMatchID = nil },
                    onBackToChat: { dismiss() }
                )
                .id(matchID)
            } else {
                lobbyView
            }
        }
        .onAppear {
            if openMatchID == nil,
               let active = manager.activeMatch(forPeer: peerKey),
               active.status == .active {
                openMatchID = active.id
            }
        }
    }

    // MARK: - Lobby View (Chess.com Home UX)

    private var lobbyView: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(ChessTheme.primaryGreen.opacity(0.22))
                            .frame(width: 38, height: 38)
                        Text(String(localNickname.prefix(1)).uppercased())
                            .font(.bitchatSystem(size: 17, weight: .bold))
                            .foregroundColor(ChessTheme.primaryGreen)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(localNickname)
                            .font(.bitchatSystem(size: 16, weight: .bold))
                            .foregroundColor(ChessTheme.textPrimary)
                        Text(verbatim: "FIDE Mesh Rating")
                            .font(.bitchatSystem(size: 11, weight: .medium))
                            .foregroundColor(ChessTheme.textSecondary)
                    }
                }
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark")
                        .font(.bitchatSystem(size: 14, weight: .bold))
                        .foregroundColor(ChessTheme.textSecondary)
                        .frame(width: 32, height: 32)
                        .background(ChessTheme.surface)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            ScrollView {
                VStack(spacing: 18) {
                    // Pending incoming invites banner
                    let incomingInvites = manager.matches(forPeer: peerKey).filter { $0.status == .incomingInvite }
                    ForEach(incomingInvites) { invite in
                        incomingInviteCard(invite)
                    }

                    // FIDE Rating Strip (Blitz / Rapid / Bullet / Classical)
                    ratingStrip

                    // Time Control + Color Picker + Big Green Play! CTA
                    VStack(spacing: 12) {
                        HStack(spacing: 10) {
                            Menu {
                                ForEach(ChessTimeControl.presets) { preset in
                                    Button(preset.displayLabel) {
                                        selectedTimeControl = preset
                                    }
                                }
                            } label: {
                                HStack {
                                    Image(systemName: iconForCategory(selectedTimeControl.category))
                                        .foregroundColor(colorForCategory(selectedTimeControl.category))
                                    Text(selectedTimeControl.displayLabel)
                                        .font(.bitchatSystem(size: 15, weight: .semibold))
                                        .foregroundColor(ChessTheme.textPrimary)
                                    Spacer()
                                    Image(systemName: "chevron.down")
                                        .font(.bitchatSystem(size: 12, weight: .semibold))
                                        .foregroundColor(ChessTheme.textSecondary)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(ChessTheme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }

                            Menu {
                                ForEach(ChessColorPreference.allCases, id: \.self) { pref in
                                    Button(pref.displayName) {
                                        selectedColorPref = pref
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(selectedColorPref == .white ? "♔" : (selectedColorPref == .black ? "♚" : "◐"))
                                        .font(.bitchatSystem(size: 16))
                                    Text(selectedColorPref.displayName)
                                        .font(.bitchatSystem(size: 14, weight: .semibold))
                                        .foregroundColor(ChessTheme.textPrimary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 12)
                                .background(ChessTheme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }

                        Button(action: {
                            let session = manager.sendChallenge(
                                toPeer: peerKey,
                                opponentName: opponentName,
                                timeControl: selectedTimeControl,
                                colorPreference: selectedColorPref
                            )
                            openMatchID = session.id
                        }) {
                            HStack(spacing: 8) {
                                Text(verbatim: "Play \(opponentName)!")
                                    .font(.bitchatSystem(size: 18, weight: .heavy))
                                    .foregroundColor(.white)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(ChessTheme.primaryGreen)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .shadow(color: ChessTheme.primaryGreenDark, radius: 0, x: 0, y: 3)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)

                    // Active & Recent Games Carousel (Chess.com center board preview)
                    let peerGames = manager.allMatchesSorted.filter { $0.status != .declined }
                    if !peerGames.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(verbatim: "Active & Recent Games")
                                .font(.bitchatSystem(size: 14, weight: .bold))
                                .foregroundColor(ChessTheme.textSecondary)
                                .padding(.horizontal, 16)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 14) {
                                    ForEach(peerGames) { game in
                                        gamePreviewCard(game)
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }

                    // Play Computer offline button + difficulty selector
                    VStack(spacing: 8) {
                        Button(action: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showDifficultyPicker.toggle()
                            }
                        }) {
                            HStack(spacing: 10) {
                                Image(systemName: "cpu")
                                    .font(.bitchatSystem(size: 18, weight: .semibold))
                                    .foregroundColor(ChessTheme.textSecondary)
                                Text(verbatim: "Play Computer")
                                    .font(.bitchatSystem(size: 16, weight: .bold))
                                    .foregroundColor(ChessTheme.textPrimary)
                                Spacer()
                                Text(selectedDifficulty.rawValue)
                                    .font(.bitchatSystem(size: 13, weight: .semibold))
                                    .foregroundColor(ChessTheme.primaryGreen)
                                Image(systemName: showDifficultyPicker ? "chevron.up" : "chevron.down")
                                    .font(.bitchatSystem(size: 12, weight: .semibold))
                                    .foregroundColor(ChessTheme.textSecondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .background(ChessTheme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)

                        if showDifficultyPicker {
                            VStack(spacing: 6) {
                                ForEach(ChessAIDifficulty.allCases, id: \.self) { level in
                                    Button(action: {
                                        selectedDifficulty = level
                                        let session = manager.startComputerMatch(
                                            timeControl: selectedTimeControl,
                                            colorPreference: selectedColorPref,
                                            difficulty: level
                                        )
                                        openMatchID = session.id
                                    }) {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(level.rawValue)
                                                    .font(.bitchatSystem(size: 15, weight: .bold))
                                                    .foregroundColor(ChessTheme.textPrimary)
                                                Text(verbatim: "Est. FIDE \(level.displayRating)")
                                                    .font(.bitchatSystem(size: 12))
                                                    .foregroundColor(ChessTheme.textSecondary)
                                            }
                                            Spacer()
                                            Text(level == .beginner ? "♟" : (level == .intermediate ? "♞" : "♛"))
                                                .font(.bitchatSystem(size: 20))
                                                .foregroundColor(level == selectedDifficulty ? ChessTheme.primaryGreen : ChessTheme.textSecondary)
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                        .background(ChessTheme.surfaceElevated)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(level == selectedDifficulty ? ChessTheme.primaryGreen : Color.clear, lineWidth: 1.5)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 24)
            }
        }
    }

    private var ratingStrip: some View {
        HStack(spacing: 8) {
            ForEach([ChessRatingCategory.blitz, .rapid, .bullet, .classical], id: \.self) { cat in
                let stats = manager.ratingProfile.stats(for: cat)
                VStack(spacing: 4) {
                    Text(cat.displayName)
                        .font(.bitchatSystem(size: 11, weight: .medium))
                        .foregroundColor(ChessTheme.textSecondary)
                    Image(systemName: iconForCategory(cat))
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(colorForCategory(cat))
                    Text(verbatim: "\(stats.rating)\(stats.isProvisional ? "?" : "")")
                        .font(.bitchatSystem(size: 16, weight: .heavy, design: .rounded))
                        .foregroundColor(ChessTheme.textPrimary)
                    Text(verbatim: "\(stats.wins)W-\(stats.draws)D-\(stats.losses)L")
                        .font(.bitchatSystem(size: 9, weight: .medium))
                        .foregroundColor(ChessTheme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(ChessTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 16)
    }

    private func incomingInviteCard(_ invite: ChessMatchSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "♟️ \(invite.opponentName) (\(invite.opponentRating)) challenged you!")
                    .font(.bitchatSystem(size: 14, weight: .bold))
                    .foregroundColor(ChessTheme.textPrimary)
                Spacer()
                Text(invite.timeControl.displayLabel)
                    .font(.bitchatSystem(size: 12, weight: .semibold))
                    .foregroundColor(ChessTheme.primaryGreen)
            }
            HStack(spacing: 10) {
                Button(action: {
                    manager.acceptInvite(gameId: invite.id)
                    openMatchID = invite.id
                }) {
                    Text(verbatim: "Accept")
                        .font(.bitchatSystem(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(ChessTheme.primaryGreen)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button(action: {
                    manager.declineInvite(gameId: invite.id)
                }) {
                    Text(verbatim: "Decline")
                        .font(.bitchatSystem(size: 14, weight: .semibold))
                        .foregroundColor(ChessTheme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(ChessTheme.surfaceElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(ChessTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(ChessTheme.primaryGreen.opacity(0.6), lineWidth: 1.5)
        )
        .padding(.horizontal, 16)
    }

    private func gamePreviewCard(_ game: ChessMatchSession) -> some View {
        Button(action: { openMatchID = game.id }) {
            VStack(spacing: 8) {
                ChessMiniBoardView(state: game.state, perspective: game.localColor)
                    .frame(width: 150, height: 150)

                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(game.opponentName)
                            .font(.bitchatSystem(size: 13, weight: .bold))
                            .foregroundColor(ChessTheme.textPrimary)
                            .lineLimit(1)
                        Text(verbatim: "\(game.opponentRating) • \(game.timeControl.displayLabel)")
                            .font(.bitchatSystem(size: 11))
                            .foregroundColor(ChessTheme.textSecondary)
                    }
                    Spacer()
                    if game.isLocalTurn {
                        Circle()
                            .fill(ChessTheme.primaryGreen)
                            .frame(width: 8, height: 8)
                    }
                }
            }
            .padding(10)
            .frame(width: 170)
            .background(ChessTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func iconForCategory(_ cat: ChessRatingCategory) -> String {
        switch cat {
        case .bullet: return "hare.fill"
        case .blitz: return "bolt.fill"
        case .rapid: return "timer"
        case .classical: return "sun.max.fill"
        }
    }

    private func colorForCategory(_ cat: ChessRatingCategory) -> Color {
        switch cat {
        case .bullet: return Color(red: 0.90, green: 0.66, blue: 0.25)
        case .blitz: return Color(red: 0.98, green: 0.80, blue: 0.20)
        case .rapid: return ChessTheme.primaryGreen
        case .classical: return Color(red: 0.96, green: 0.65, blue: 0.14)
        }
    }
}

// MARK: - Active Match View (Chess.com Board UX)

struct ChessMatchView: View {
    let session: ChessMatchSession
    let localNickname: String
    var manager: ChessSessionManager
    let onOpenMatch: (String) -> Void
    let onBackToLobby: () -> Void
    let onBackToChat: () -> Void

    @State private var selectedSquare: ChessSquare?
    @State private var pendingPromotion: (from: ChessSquare, to: ChessSquare)?
    @State private var isBoardFlipped = false
    @State private var viewingPly: Int? // nil = live latest position

    private var perspective: ChessColor {
        isBoardFlipped ? session.localColor.opposite : session.localColor
    }

    private var displayedState: ChessGameState {
        if let ply = viewingPly {
            if ply == 0 { return ChessGameState() }
            if ply <= session.state.moveHistory.count,
               let fenState = ChessGameState.fromFEN(session.state.moveHistory[ply - 1].fenAfter) {
                return fenState
            }
        }
        return session.state
    }

    private var displayedLastMove: ChessMove? {
        if let ply = viewingPly {
            return ply > 0 && ply <= session.state.moveHistory.count
                ? session.state.moveHistory[ply - 1].move
                : nil
        }
        return session.state.moveHistory.last?.move
    }

    private var isViewingLive: Bool {
        viewingPly == nil || viewingPly == session.state.moveHistory.count
    }

    private var legalTargetsForSelection: Set<ChessSquare> {
        guard isViewingLive, let sel = selectedSquare else { return [] }
        return Set(session.state.legalMoves(from: sel).map(\.to))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar with SAN move list strip
            VStack(spacing: 6) {
                HStack {
                    Button(action: onBackToLobby) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text(verbatim: "Chess")
                        }
                        .font(.bitchatSystem(size: 14, weight: .semibold))
                        .foregroundColor(ChessTheme.textSecondary)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(verbatim: "bitchat chess")
                        .font(.bitchatSystem(size: 15, weight: .heavy))
                        .foregroundColor(ChessTheme.textPrimary)

                    Spacer()

                    Text(session.timeControl.displayLabel)
                        .font(.bitchatSystem(size: 12, weight: .bold))
                        .foregroundColor(ChessTheme.primaryGreen)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                moveStrip
            }

            // Incoming draw offer banner
            if session.incomingDrawOfferPly != nil && session.status == .active {
                HStack(spacing: 10) {
                    Text(verbatim: "\(session.opponentName) offered a draw")
                        .font(.bitchatSystem(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Button {
                        manager.respondToDrawOffer(in: session.id, accept: true)
                    } label: {
                        Text(verbatim: "Accept")
                    }
                    .font(.bitchatSystem(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ChessTheme.primaryGreen)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    Button {
                        manager.respondToDrawOffer(in: session.id, accept: false)
                    } label: {
                        Text(verbatim: "Decline")
                    }
                    .font(.bitchatSystem(size: 13, weight: .semibold))
                    .foregroundColor(ChessTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(ChessTheme.surfaceElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(ChessTheme.surface)
            }

            Spacer(minLength: 6)

            // Top player bar (opponent unless flipped)
            let topColor = perspective.opposite
            playerBar(for: topColor)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)

            // 8x8 Interactive Board + Overlays
            ZStack {
                ChessBoardView(
                    state: displayedState,
                    perspective: perspective,
                    isInteractive: isViewingLive && session.isLocalTurn,
                    selectedSquare: isViewingLive ? selectedSquare : nil,
                    legalTargets: legalTargetsForSelection,
                    lastMove: displayedLastMove,
                    onTapSquare: handleSquareTap
                )
                .padding(.horizontal, 8)

                if let promo = pendingPromotion {
                    promotionOverlay(from: promo.from, to: promo.to)
                }

                if session.status == .awaitingAccept {
                    statusOverlay(title: "Waiting for \(session.opponentName)…", subtitle: "Challenge sent over bitchat")
                } else if session.status == .declined {
                    statusOverlay(title: "Challenge declined", subtitle: "\(session.opponentName) declined this game")
                } else if session.status == .finished && isViewingLive {
                    gameOverOverlay
                }
            }

            // Bottom player bar (local unless flipped)
            playerBar(for: perspective)
                .padding(.horizontal, 12)
                .padding(.top, 6)

            Spacer(minLength: 6)

            // Bottom Action Bar (Options | Chat | < | >)
            bottomActionBar
        }
    }

    private var moveStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if session.state.moveHistory.isEmpty {
                    Text(verbatim: session.status == .declined ? "Challenge declined" : (session.status == .awaitingAccept ? "Awaiting opponent…" : "White to move"))
                        .font(.bitchatSystem(size: 12, weight: .medium))
                        .foregroundColor(ChessTheme.textSecondary)
                } else {
                    ForEach(session.state.moveHistory, id: \.ply) { rec in
                        let isWhiteMove = rec.ply % 2 == 1
                        let moveNum = (rec.ply + 1) / 2
                        let isCurrent = (viewingPly ?? session.state.moveHistory.count) == rec.ply
                        Button(action: { viewingPly = rec.ply }) {
                            HStack(spacing: 2) {
                                if isWhiteMove {
                                    Text(verbatim: "\(moveNum).")
                                        .foregroundColor(ChessTheme.textSecondary)
                                }
                                Text(rec.san)
                                    .foregroundColor(isCurrent ? .white : ChessTheme.textPrimary)
                                    .fontWeight(isCurrent ? .bold : .medium)
                            }
                            .font(.bitchatSystem(size: 12, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(isCurrent ? ChessTheme.primaryGreen.opacity(0.35) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)
        }
        .frame(height: 26)
        .background(ChessTheme.surface.opacity(0.7))
    }

    private func playerBar(for color: ChessColor) -> some View {
        let isLocal = color == session.localColor
        let name = isLocal ? localNickname : session.opponentName
        let rating = isLocal
            ? manager.ratingProfile.stats(for: session.timeControl.category).rating
            : session.opponentRating
        let remainingMs = color == .white ? session.whiteRemainingMs : session.blackRemainingMs
        let isTicking = session.status == .active && !session.state.outcome.isFinished && session.state.activeColor == color
        let captured = session.state.capturedPieces(by: color)
        let advantage = session.state.materialAdvantage(for: color)

        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(color == .white ? Color(white: 0.92) : Color(white: 0.22))
                    .frame(width: 34, height: 34)
                Text(color == .white ? "♔" : "♚")
                    .font(.bitchatSystem(size: 20))
                    .foregroundColor(color == .white ? .black : .white)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(name)
                        .font(.bitchatSystem(size: 14, weight: .bold))
                        .foregroundColor(ChessTheme.textPrimary)
                        .lineLimit(1)
                    Text(verbatim: "(\(rating))")
                        .font(.bitchatSystem(size: 12, weight: .semibold))
                        .foregroundColor(ChessTheme.textSecondary)
                }

                HStack(spacing: 2) {
                    ForEach(Array(captured.prefix(10).enumerated()), id: \.offset) { _, p in
                        Text(p.unicodeSymbol)
                            .font(.bitchatSystem(size: 11))
                            .foregroundColor(ChessTheme.textSecondary)
                    }
                    if advantage > 0 {
                        Text(verbatim: "+\(advantage)")
                            .font(.bitchatSystem(size: 11, weight: .bold))
                            .foregroundColor(ChessTheme.primaryGreen)
                            .padding(.leading, 3)
                    }
                }
            }

            Spacer()

            if !session.timeControl.isUnlimited {
                let isLow = remainingMs < 30_000
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.bitchatSystem(size: 12, weight: .semibold))
                    Text(formatClock(ms: remainingMs))
                        .font(.bitchatSystem(size: 16, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(isTicking ? (isLow ? .white : .black) : ChessTheme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    isTicking
                        ? (isLow ? ChessTheme.checkRed : Color.white)
                        : ChessTheme.surface
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ChessTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var bottomActionBar: some View {
        HStack {
            Menu {
                Button { isBoardFlipped.toggle() } label: { Text(verbatim: "Flip Board") }
                if session.status == .active && !session.state.outcome.isFinished {
                    Button { manager.offerDraw(in: session.id) } label: { Text(verbatim: "Offer Draw") }
                    Button(role: .destructive) { manager.resign(in: session.id) } label: { Text(verbatim: "Resign") }
                }
                if session.status == .finished {
                    Button {
                        if let next = manager.requestRematch(from: session.id) {
                            onOpenMatch(next.id)
                        }
                    } label: {
                        Text(verbatim: "Rematch")
                    }
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: "line.3.horizontal")
                        .font(.bitchatSystem(size: 18, weight: .semibold))
                    Text(verbatim: "Options")
                        .font(.bitchatSystem(size: 10))
                }
                .foregroundColor(ChessTheme.textSecondary)
                .frame(maxWidth: .infinity)
            }

            Button(action: onBackToChat) {
                VStack(spacing: 2) {
                    Image(systemName: "bubble.left.fill")
                        .font(.bitchatSystem(size: 18, weight: .semibold))
                    Text(verbatim: "Chat")
                        .font(.bitchatSystem(size: 10))
                }
                .foregroundColor(ChessTheme.textSecondary)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)

            Button(action: stepBackward) {
                VStack(spacing: 2) {
                    Image(systemName: "chevron.left")
                        .font(.bitchatSystem(size: 18, weight: .bold))
                    Text(verbatim: "Back")
                        .font(.bitchatSystem(size: 10))
                }
                .foregroundColor(canStepBackward ? ChessTheme.textPrimary : ChessTheme.textSecondary.opacity(0.4))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(!canStepBackward)

            Button(action: stepForward) {
                VStack(spacing: 2) {
                    Image(systemName: "chevron.right")
                        .font(.bitchatSystem(size: 18, weight: .bold))
                    Text(verbatim: "Forward")
                        .font(.bitchatSystem(size: 10))
                }
                .foregroundColor(canStepForward ? ChessTheme.textPrimary : ChessTheme.textSecondary.opacity(0.4))
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.plain)
            .disabled(!canStepForward)
        }
        .padding(.vertical, 10)
        .background(ChessTheme.surface)
    }

    private func promotionOverlay(from: ChessSquare, to: ChessSquare) -> some View {
        VStack(spacing: 12) {
            Text(verbatim: "Promote Pawn")
                .font(.bitchatSystem(size: 15, weight: .bold))
                .foregroundColor(.white)
            HStack(spacing: 12) {
                ForEach(ChessPieceType.promotionChoices, id: \.self) { promo in
                    Button(action: {
                        let move = ChessMove(from: from, to: to, promotion: promo)
                        _ = manager.makeLocalMove(move, in: session.id)
                        pendingPromotion = nil
                        selectedSquare = nil
                        viewingPly = nil
                    }) {
                        ChessPieceGlyph(piece: ChessPiece(color: session.localColor, type: promo), size: 36)
                            .frame(width: 52, height: 52)
                            .background(ChessTheme.surfaceElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .background(ChessTheme.surface.opacity(0.96))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 12)
    }

    private func statusOverlay(title: String, subtitle: String) -> some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.bitchatSystem(size: 16, weight: .bold))
                .foregroundColor(.white)
            Text(subtitle)
                .font(.bitchatSystem(size: 13))
                .foregroundColor(ChessTheme.textSecondary)
        }
        .padding(18)
        .background(ChessTheme.surface.opacity(0.94))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var gameOverOverlay: some View {
        VStack(spacing: 10) {
            Text(outcomeTitle)
                .font(.bitchatSystem(size: 20, weight: .heavy))
                .foregroundColor(.white)
            Text(outcomeSubtitle)
                .font(.bitchatSystem(size: 13, weight: .medium))
                .foregroundColor(ChessTheme.textSecondary)

            if let upd = session.localRatingUpdate {
                let sign = upd.delta >= 0 ? "+" : ""
                Text(verbatim: "FIDE \(upd.oldRating) → \(upd.newRating) (\(sign)\(upd.delta)) • K=\(upd.kFactor)")
                    .font(.bitchatSystem(size: 14, weight: .bold, design: .rounded))
                    .foregroundColor(upd.delta >= 0 ? ChessTheme.primaryGreen : ChessTheme.checkRed)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(ChessTheme.surfaceElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 10) {
                Button(action: {
                    if let next = manager.requestRematch(from: session.id) {
                        onOpenMatch(next.id)
                    }
                }) {
                    Text(verbatim: "Rematch")
                        .font(.bitchatSystem(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(ChessTheme.primaryGreen)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button(action: onBackToLobby) {
                    Text(verbatim: "Lobby")
                        .font(.bitchatSystem(size: 15, weight: .semibold))
                        .foregroundColor(ChessTheme.textPrimary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(ChessTheme.surfaceElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .background(ChessTheme.surface.opacity(0.95))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 14)
    }

    private var outcomeTitle: String {
        switch session.state.outcome {
        case .ongoing: return ""
        case .draw: return "Draw"
        case .win(let winner, _):
            return winner == session.localColor ? "You Won!" : "\(session.opponentName) Won"
        }
    }

    private var outcomeSubtitle: String {
        switch session.state.outcome {
        case .ongoing: return ""
        case .win(_, let reason), .draw(let reason):
            switch reason {
            case .checkmate: return "by Checkmate"
            case .stalemate: return "by Stalemate"
            case .insufficientMaterial: return "by Insufficient Material"
            case .fiftyMoveRule: return "by 50-Move Rule"
            case .threefoldRepetition: return "by Threefold Repetition"
            case .resignation: return "by Resignation"
            case .drawAgreement: return "by Agreement"
            case .timeout: return "on Time"
            case .timeoutInsufficientMaterial: return "Timeout vs Insufficient Material"
            }
        }
    }

    // MARK: - Interaction

    private func handleSquareTap(_ square: ChessSquare) {
        if let sel = selectedSquare {
            let candidates = session.state.legalMoves(from: sel).filter { $0.to == square }
            if !candidates.isEmpty {
                if candidates.count > 1 {
                    pendingPromotion = (from: sel, to: square)
                } else if let move = candidates.first {
                    _ = manager.makeLocalMove(move, in: session.id)
                    selectedSquare = nil
                    viewingPly = nil
                }
                return
            }
        }
        if let piece = session.state.piece(at: square), piece.color == session.localColor {
            selectedSquare = (selectedSquare == square) ? nil : square
        } else {
            selectedSquare = nil
        }
    }

    private var canStepBackward: Bool {
        let cur = viewingPly ?? session.state.moveHistory.count
        return cur > 0
    }

    private var canStepForward: Bool {
        guard let cur = viewingPly else { return false }
        return cur < session.state.moveHistory.count
    }

    private func stepBackward() {
        let cur = viewingPly ?? session.state.moveHistory.count
        if cur > 0 { viewingPly = cur - 1 }
    }

    private func stepForward() {
        guard let cur = viewingPly else { return }
        if cur + 1 >= session.state.moveHistory.count {
            viewingPly = nil
        } else {
            viewingPly = cur + 1
        }
    }

    private func formatClock(ms: Int) -> String {
        let clamped = max(0, ms)
        let totalSec = (clamped / 1000) + ((clamped % 1000) > 0 ? 1 : 0)
        let mins = totalSec / 60
        let secs = totalSec % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
