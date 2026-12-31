//
// ChessEngineTests.swift
// bitchatTests
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("Chess Engine, FIDE Rating & Protocol")
struct ChessEngineTests {

    @Test("Initial position has 20 legal moves and FEN roundtrips")
    func initialPositionAndFEN() {
        let state = ChessGameState()
        #expect(state.legalMoves().count == 20)
        #expect(state.toFEN() == ChessGameState.initialFEN)
        let parsed = ChessGameState.fromFEN(state.toFEN())
        #expect(parsed?.toFEN() == ChessGameState.initialFEN)
    }

    @Test("Scholar's mate ends in checkmate with # SAN")
    func scholarsMate() {
        var state = ChessGameState()
        for uci in ["e2e4", "e7e5", "f1c4", "b8c6", "d1h5", "g8f6", "h5f7"] {
            let move = ChessMove(uci: uci)!
            state = state.applying(move)!
        }
        #expect(state.outcome == .win(winner: .white, reason: .checkmate))
        #expect(state.moveHistory.last?.san == "Qxf7#")
    }

    @Test("Castling works when legal and is blocked when passing through check")
    func castlingRules() {
        // Legal kingside castling
        let state = ChessGameState.fromFEN("r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 0 1")!
        let castleKS = ChessMove(uci: "e1g1")!
        let after = state.applying(castleKS)!
        #expect(after.piece(at: ChessSquare(algebraic: "g1")!) == ChessPiece(color: .white, type: .king))
        #expect(after.piece(at: ChessSquare(algebraic: "f1")!) == ChessPiece(color: .white, type: .rook))
        #expect(after.moveHistory.last?.san == "O-O")

        // Blocked by rook attacking f1
        let attacked = ChessGameState.fromFEN("5r2/8/8/8/8/8/8/R3K2R w KQ - 0 1")!
        #expect(attacked.applying(castleKS) == nil)
    }

    @Test("En passant capture works and respects horizontal pin")
    func enPassantRules() {
        var state = ChessGameState.fromFEN("4k3/8/8/3pP3/8/8/8/4K3 w - d6 0 1")!
        let ep = ChessMove(uci: "e5d6")!
        state = state.applying(ep)!
        #expect(state.piece(at: ChessSquare(algebraic: "d6")!) == ChessPiece(color: .white, type: .pawn))
        #expect(state.piece(at: ChessSquare(algebraic: "d5")!) == nil)

        // Horizontal pin: White king on a5, Black rook on h5, pawns on d5/e5 -> e5xd6 exposes king!
        let pinned = ChessGameState.fromFEN("4k3/8/8/K2pP2r/8/8/8/8 w - d6 0 1")!
        #expect(pinned.applying(ep) == nil)
    }

    @Test("Pawn promotion supports Q/R/B/N")
    func pawnPromotion() {
        let state = ChessGameState.fromFEN("4k3/P7/8/8/8/8/8/4K3 w - - 0 1")!
        let promoMoves = state.legalMoves(from: ChessSquare(algebraic: "a7")!)
        #expect(promoMoves.count == 4)
        let after = state.applying(ChessMove(uci: "a7a8q")!)!
        #expect(after.piece(at: ChessSquare(algebraic: "a8")!) == ChessPiece(color: .white, type: .queen))
        #expect(after.moveHistory.last?.san == "a8=Q+")
    }

    @Test("Stalemate and insufficient material detection")
    func drawConditions() {
        // Stalemate: Black king on h8, White king on f7, White queen on g6
        let stale = ChessGameState.fromFEN("7k/5K2/6Q1/8/8/8/8/8 b - - 0 1")!
        #expect(stale.legalMoves().isEmpty)
        #expect(!stale.isInCheck(.black))

        // Insufficient material: K+B vs K+B on same-colored squares
        let insuff = ChessGameState.fromFEN("4k3/8/8/2b5/8/4B3/8/4K3 w - - 0 1")!
        #expect(insuff.isInsufficientMaterial())

        // FIDE timeout vs lone king is a draw
        let loneKing = ChessGameState.fromFEN("4k3/8/8/8/8/8/4P3/4K3 w - - 0 1")!
        let flagged = loneKing.timedOut(loser: .white)
        #expect(flagged.outcome == .draw(reason: .timeoutInsufficientMaterial))
    }

    @Test("FIDE Elo rating K-factors, 400-point cap, and 1400 floor")
    func fideRatingRegulations() {
        // Provisional player (< 30 games, < 2300): K = 40
        let newPlayer = FideCategoryStats(rating: 1400, gamesPlayed: 0, peakRating: 1400)
        #expect(FideRatingCalculator.kFactor(rating: 1400, gamesPlayed: 0, peakRating: 1400) == 40)

        // Win against equal 1400 opponent: +20
        let winUpdate = FideRatingCalculator.calculateUpdate(player: newPlayer, opponentRating: 1400, actualScore: 1.0)
        #expect(winUpdate.delta == 20)
        #expect(winUpdate.newRating == 1420)

        // Loss at 1400 floor stays at 1400
        let lossUpdate = FideRatingCalculator.calculateUpdate(player: newPlayer, opponentRating: 1400, actualScore: 0.0)
        #expect(lossUpdate.newRating == 1400)

        // Established < 2400: K = 20
        #expect(FideRatingCalculator.kFactor(rating: 1850, gamesPlayed: 35, peakRating: 1900) == 20)

        // Once peak >= 2400, K = 10 permanently even if current rating drops below 2400
        #expect(FideRatingCalculator.kFactor(rating: 2350, gamesPlayed: 80, peakRating: 2410) == 10)

        // 400-point difference cap: expected score vs 2400 is identical to vs 1800 for a 1400 player
        let e1800 = FideRatingCalculator.expectedScore(playerRating: 1400, opponentRating: 1800)
        let e2400 = FideRatingCalculator.expectedScore(playerRating: 1400, opponentRating: 2400)
        #expect(abs(e1800 - e2400) < 1e-9)
    }

    @Test("Wire protocol roundtrip and deterministic random color resolution")
    func wireProtocolRoundtrip() {
        let msg = ChessWireMessage(
            t: .invite,
            g: "abc12345",
            tc: 600,
            inc: 0,
            col: "r",
            elo: 1520,
            gms: 12,
            pk: 1540
        )
        let encoded = msg.encode()!
        #expect(encoded.hasPrefix(ChessWireMessage.prefix))
        let decoded = ChessWireMessage.decode(encoded)
        #expect(decoded == msg)
        #expect(ChessWireMessage.isChessWireMessage(encoded))

        let c1 = ChessWireMessage.resolveChallengerColor(preference: .random, gameId: "abc12345")
        let c2 = ChessWireMessage.resolveChallengerColor(preference: .random, gameId: "abc12345")
        #expect(c1 == c2)
    }

    @Test("A 3+10 game is rapid under the FIDE 60-move estimate")
    func threePlusTenIsRapid() {
        let control = ChessTimeControl(initialSeconds: 180, incrementSeconds: 10)
        #expect(control.category == .rapid)
        #expect(ChessTimeControl(initialSeconds: 180, incrementSeconds: 2).category == .blitz)
    }

    @Test("Chess control packets stay out of chat previews")
    func chessPacketsStayOutOfPreviews() {
        let encoded = ChessWireMessage(t: .move, g: "abc12345", ply: 1, u: "e2e4").encode()!
        #expect(MessageInteractionCodec.formattedPreview(for: encoded) == "Chess")
        #expect(!MessageInteractionCodec.formattedPreview(for: encoded).contains("[BCCHESS:"))
    }

    @Test("Invites and rematches notify while move packets stay silent")
    func chessChallengesAreNotSilent() {
        let invite = ChessWireMessage(t: .invite, g: "abc12345", tc: 180, inc: 10, col: "w", elo: 1400).encode()!
        let rematch = ChessWireMessage(t: .rematch, g: "abc12345", ng: "def67890").encode()!
        let move = ChessWireMessage(t: .move, g: "abc12345", ply: 1, u: "e2e4").encode()!
        #expect(ChessWireMessage.isChessChallenge(invite))
        #expect(ChessWireMessage.isChessChallenge(rematch))
        #expect(!ChessWireMessage.isChessChallenge(move))
        #expect(ChessWireMessage.isSilentChessPacket(move))
        #expect(!ChessWireMessage.isSilentChessPacket(invite))
        #expect(NotificationServiceProcessor.isChessChallengeContent(invite))
        #expect(!NotificationServiceProcessor.isChessChallengeContent(move))
        let spacedInvite = "[BCCHESS:v1]{\"g\":\"abc12345\",\"t\" : \"invite\"}"
        #expect(NotificationServiceProcessor.isChessChallengeContent(spacedInvite))
        #expect(ChessWireMessage.isChessChallenge(spacedInvite))
    }

    @Test("A chess invite remains an inbox preview candidate")
    func chessInviteStaysEligibleForInboxPreview() {
        let invite = BitchatMessage(
            sender: "alice",
            content: ChessWireMessage(t: .invite, g: "abc12345", tc: 180, inc: 10, col: "w", elo: 1400).encode()!,
            timestamp: Date(),
            isRelay: false
        )
        let move = BitchatMessage(
            sender: "alice",
            content: ChessWireMessage(t: .move, g: "abc12345", ply: 1, u: "e2e4").encode()!,
            timestamp: Date(),
            isRelay: false
        )
        #expect(MessageInteractionCodec.latestPreviewMessage(in: [invite])?.id == invite.id)
        #expect(MessageInteractionCodec.latestPreviewMessage(in: [invite, move])?.id == invite.id)
    }

    @Test("History restore skips invitations already accepted or declined")
    @MainActor
    func historyRestoreSkipsAnsweredInvites() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.restore.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        var packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)] = []
        for index in 0..<10 {
            let gameId = String(format: "declined%02d", index)
            packets.append((
                raw: ChessWireMessage(t: .invite, g: gameId, tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
                messageID: "invite-\(index)",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            ))
            packets.append((
                raw: ChessWireMessage(t: .decline, g: gameId).encode()!,
                messageID: "decline-\(index)",
                peerKey: "peer-a",
                senderName: "me",
                isLocal: true
            ))
        }
        packets.append((
            raw: ChessWireMessage(t: .invite, g: "pending01", tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
            messageID: "invite-pending",
            peerKey: "peer-a",
            senderName: "alice",
            isLocal: false
        ))
        manager.restoreHistoricalPackets(packets)
        #expect(manager.matches["pending01"]?.status == .incomingInvite)
        #expect(manager.pendingInviteCount(forPeer: "peer-a") == 1)
        #expect(manager.matches["declined00"] == nil)
    }

    @Test("History restore keeps a pending rematch after skipping the answered source invite")
    @MainActor
    func historyRestoreKeepsPendingRematchAfterAnsweredInvite() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.rematch.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)] = [
            (
                raw: ChessWireMessage(t: .invite, g: "gameaaaa", tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
                messageID: "invite-a",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            ),
            (
                raw: ChessWireMessage(t: .accept, g: "gameaaaa").encode()!,
                messageID: "accept-a",
                peerKey: "peer-a",
                senderName: "me",
                isLocal: true
            ),
            (
                raw: ChessWireMessage(t: .rematch, g: "gameaaaa", tc: 600, inc: 0, elo: 1400, ng: "gamebbbb").encode()!,
                messageID: "rematch-b",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            )
        ]
        manager.restoreHistoricalPackets(packets)
        #expect(manager.matches["gameaaaa"] == nil)
        #expect(manager.matches["gamebbbb"]?.status == .incomingInvite)
        #expect(manager.matches["gamebbbb"]?.localColor == .white)
    }

    @Test("History restore keeps a pending rematch after a locally sent invitation")
    @MainActor
    func historyRestoreKeepsPendingRematchAfterLocalInvite() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.local-rematch.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)] = [
            (
                raw: ChessWireMessage(t: .invite, g: "gameaaaa", tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
                messageID: "invite-a",
                peerKey: "peer-a",
                senderName: "me",
                isLocal: true
            ),
            (
                raw: ChessWireMessage(t: .accept, g: "gameaaaa").encode()!,
                messageID: "accept-a",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            ),
            (
                raw: ChessWireMessage(t: .rematch, g: "gameaaaa", tc: 600, inc: 0, elo: 1400, ng: "gamebbbb").encode()!,
                messageID: "rematch-b",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            )
        ]
        manager.restoreHistoricalPackets(packets)
        #expect(manager.matches["gameaaaa"] == nil)
        #expect(manager.matches["gamebbbb"]?.status == .incomingInvite)
        #expect(manager.matches["gamebbbb"]?.localColor == .black)
    }

    @Test("History restore caches a local invitation before an earlier rematch")
    @MainActor
    func historyRestoreResolvesSourceBeforeOutOfOrderRematch() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.ooo-rematch.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)] = [
            (
                raw: ChessWireMessage(t: .accept, g: "gameaaaa").encode()!,
                messageID: "accept-a",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            ),
            (
                raw: ChessWireMessage(t: .rematch, g: "gameaaaa", tc: 600, inc: 0, elo: 1400, ng: "gamebbbb").encode()!,
                messageID: "rematch-b",
                peerKey: "peer-a",
                senderName: "alice",
                isLocal: false
            ),
            (
                raw: ChessWireMessage(t: .invite, g: "gameaaaa", tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
                messageID: "invite-a",
                peerKey: "peer-a",
                senderName: "me",
                isLocal: true
            )
        ]
        manager.restoreHistoricalPackets(packets)
        #expect(manager.matches["gameaaaa"] == nil)
        #expect(manager.matches["gamebbbb"]?.status == .incomingInvite)
        #expect(manager.matches["gamebbbb"]?.localColor == .black)
    }

    @Test("Migrating a conversation alias keeps a cached rematch source authorized")
    @MainActor
    func migratePeerKeyUpdatesCachedRematchSource() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.migrate-source.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)] = [
            (
                raw: ChessWireMessage(t: .invite, g: "gameaaaa", tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
                messageID: "invite-a",
                peerKey: "noise-a",
                senderName: "alice",
                isLocal: false
            ),
            (
                raw: ChessWireMessage(t: .accept, g: "gameaaaa").encode()!,
                messageID: "accept-a",
                peerKey: "noise-a",
                senderName: "me",
                isLocal: true
            )
        ]
        manager.restoreHistoricalPackets(packets)
        manager.migratePeerKey(from: "noise-a", to: "ble-a")
        let rematch = ChessWireMessage(t: .rematch, g: "gameaaaa", tc: 600, inc: 0, elo: 1400, ng: "gamebbbb").encode()!
        #expect(manager.handleIncomingMessage(rematch, messageID: "rematch-b", fromPeer: "ble-a", senderName: "alice"))
        #expect(manager.matches["gamebbbb"]?.status == .incomingInvite)
        #expect(manager.matches["gamebbbb"]?.peerKey == "ble-a")
    }

    @Test("Migrating a conversation alias keeps an active match owned by the new peer key")
    @MainActor
    func migratePeerKeyKeepsActiveMatchOnTheNewAlias() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.migrate-active.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let invite = ChessWireMessage(t: .invite, g: "gamecccc", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(invite, messageID: "invite-c", fromPeer: "noise-c", senderName: "alice"))
        manager.acceptInvite(gameId: "gamecccc")
        manager.migratePeerKey(from: "noise-c", to: "ble-c")
        let move = ChessWireMessage(t: .move, g: "gamecccc", ply: 1, u: "e2e4").encode()!
        #expect(manager.handleIncomingMessage(move, messageID: "move-c", fromPeer: "ble-c", senderName: "alice"))
        #expect(manager.matches["gamecccc"]?.peerKey == "ble-c")
        #expect(manager.matches["gamecccc"]?.state.moveHistory.count == 1)
    }

    @Test("Local computer games prune finished history at the retention cap")
    @MainActor
    func localComputerGamesPruneAtRetentionCap() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.localprune.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        manager.onSendWireMessage = { _, _ in }
        var firstID: String?
        for _ in 0..<101 {
            let session = manager.startComputerMatch(
                timeControl: .defaultRapid,
                colorPreference: .white,
                difficulty: .beginner
            )
            if firstID == nil { firstID = session.id }
            manager.resign(in: session.id)
            #expect(manager.matches[session.id]?.status == .finished)
        }
        #expect(manager.matches.count == 100)
        #expect(manager.matches[firstID!] == nil)
    }

    @Test("Completed local draw accepts remain prunable at the retention cap")
    @MainActor
    func completedDrawsStayPrunable() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.prune.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        manager.onSendWireMessage = { _, _ in }
        for index in 0..<101 {
            let gameId = String(format: "draw%03d", index)
            let invite = ChessWireMessage(t: .invite, g: gameId, tc: 600, inc: 0, col: "w", elo: 1400).encode()!
            #expect(manager.handleIncomingMessage(invite, messageID: "invite-\(index)", fromPeer: "peer-b", senderName: "bob"))
            manager.acceptInvite(gameId: gameId)
            let offer = ChessWireMessage(t: .drawOffer, g: gameId, ply: 0).encode()!
            #expect(manager.handleIncomingMessage(offer, messageID: "offer-\(index)", fromPeer: "peer-b", senderName: "bob"))
            manager.respondToDrawOffer(in: gameId, accept: true)
            #expect(manager.matches[gameId]?.status == .finished)
        }
        let pending = ChessWireMessage(t: .invite, g: "keep-me", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(pending, messageID: "invite-keep", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches.count == 101)
        #expect(manager.matches["draw000"] == nil)
        #expect(manager.matches["keep-me"]?.status == .incomingInvite)
    }

    @Test("Unresolved crossed resignations stay available after the retention cap")
    @MainActor
    func unresolvedResignationsStayForReconciliation() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.resign.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        manager.onSendWireMessage = { _, _ in }
        let resigned = ChessWireMessage(t: .invite, g: "resign01", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(resigned, messageID: "invite-resign", fromPeer: "peer-b", senderName: "bob"))
        manager.acceptInvite(gameId: "resign01")
        manager.offerDraw(in: "resign01")
        manager.resign(in: "resign01")
        #expect(manager.matches["resign01"]?.status == .finished)
        for index in 0..<100 {
            let gameId = String(format: "draw%03d", index)
            let invite = ChessWireMessage(t: .invite, g: gameId, tc: 600, inc: 0, col: "w", elo: 1400).encode()!
            #expect(manager.handleIncomingMessage(invite, messageID: "invite-\(index)", fromPeer: "peer-b", senderName: "bob"))
            manager.acceptInvite(gameId: gameId)
            let offer = ChessWireMessage(t: .drawOffer, g: gameId, ply: 0).encode()!
            #expect(manager.handleIncomingMessage(offer, messageID: "offer-\(index)", fromPeer: "peer-b", senderName: "bob"))
            manager.respondToDrawOffer(in: gameId, accept: true)
        }
        let pending = ChessWireMessage(t: .invite, g: "keep-me", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(pending, messageID: "invite-keep", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches["resign01"]?.status == .finished)
        let delayedAccept = ChessWireMessage(t: .drawAccept, g: "resign01", ply: 0).encode()!
        #expect(manager.handleIncomingMessage(delayedAccept, messageID: "accept-resign", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches["resign01"]?.state.outcome == .draw(reason: .drawAgreement))
    }

    @Test("A matching draw decline after a crossed resignation lets the finished game prune")
    @MainActor
    func matchingDeclineClearsCrossedResignationMarker() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.decline.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        manager.onSendWireMessage = { _, _ in }
        for index in 0..<105 {
            let gameId = String(format: "cross%03d", index)
            let invite = ChessWireMessage(t: .invite, g: gameId, tc: 600, inc: 0, col: "w", elo: 1400).encode()!
            #expect(manager.handleIncomingMessage(invite, messageID: "invite-\(index)", fromPeer: "peer-b", senderName: "bob"))
            manager.acceptInvite(gameId: gameId)
            manager.offerDraw(in: gameId)
            manager.resign(in: gameId)
            let decline = ChessWireMessage(t: .drawDecline, g: gameId, ply: 0).encode()!
            #expect(manager.handleIncomingMessage(decline, messageID: "decline-\(index)", fromPeer: "peer-b", senderName: "bob"))
            #expect(manager.matches[gameId]?.status == .finished)
        }
        let pending = ChessWireMessage(t: .invite, g: "keep-me", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(pending, messageID: "invite-keep", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches.count == 101)
        #expect(manager.matches["cross000"] == nil)
        #expect(manager.matches["keep-me"]?.status == .incomingInvite)
    }

    @Test("The same chess message ID from two peers is accepted for each peer")
    @MainActor
    func duplicateMessageIDsAreScopedToThePeer() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.dedup.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let alice = ChessWireMessage(t: .invite, g: "alice001", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        let bob = ChessWireMessage(t: .invite, g: "bob00001", tc: 600, inc: 0, col: "b", elo: 1500).encode()!
        #expect(manager.handleIncomingMessage(alice, messageID: "shared-id", fromPeer: "peer-a", senderName: "alice"))
        #expect(manager.handleIncomingMessage(bob, messageID: "shared-id", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches["alice001"]?.status == .incomingInvite)
        #expect(manager.matches["bob00001"]?.status == .incomingInvite)
        #expect(!manager.handleIncomingMessage(alice, messageID: "shared-id", fromPeer: "peer-a", senderName: "alice"))
        manager.migratePeerKey(from: "peer-a", to: "ble-a")
        #expect(!manager.handleIncomingMessage(alice, messageID: "shared-id", fromPeer: "ble-a", senderName: "alice"))
    }

    @Test("A timeout overrides a locally accepted draw")
    @MainActor
    func timeoutOverridesALocallyAcceptedDraw() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.timeout.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        manager.onSendWireMessage = { _, _ in }
        let invite = ChessWireMessage(t: .invite, g: "drawtime", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(invite, messageID: "invite-drawtime", fromPeer: "peer-b", senderName: "bob"))
        manager.acceptInvite(gameId: "drawtime")
        let offer = ChessWireMessage(t: .drawOffer, g: "drawtime", ply: 0).encode()!
        #expect(manager.handleIncomingMessage(offer, messageID: "offer-drawtime", fromPeer: "peer-b", senderName: "bob"))
        manager.respondToDrawOffer(in: "drawtime", accept: true)
        #expect(manager.matches["drawtime"]?.state.outcome == .draw(reason: .drawAgreement))
        // Invite col "w" makes the sender White, so the local player is Black.
        // A timeout packet is accepted only when it names the opponent as loser.
        let timeout = ChessWireMessage(t: .timeout, g: "drawtime", loser: "w").encode()!
        #expect(manager.handleIncomingMessage(timeout, messageID: "timeout-drawtime", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches["drawtime"]?.state.outcome == .win(winner: .black, reason: .timeout))
    }

    @Test("A crossed resignation still reconciles after the process restarts")
    @MainActor
    func crossedResignationReconcilesAfterRestart() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.restart.\(UUID().uuidString)")!
        let store = FideRatingStore(defaults: defaults)
        let first = ChessSessionManager(ratingStore: store)
        first.onSendWireMessage = { _, _ in }
        let invite = ChessWireMessage(t: .invite, g: "resign01", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(first.handleIncomingMessage(invite, messageID: "invite-resign", fromPeer: "peer-b", senderName: "bob"))
        first.acceptInvite(gameId: "resign01")
        first.offerDraw(in: "resign01")
        first.resign(in: "resign01")
        #expect(first.matches["resign01"]?.status == .finished)

        let restarted = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        #expect(restarted.matches["resign01"]?.status == .finished)
        let delayedAccept = ChessWireMessage(t: .drawAccept, g: "resign01", ply: 0).encode()!
        #expect(restarted.handleIncomingMessage(delayedAccept, messageID: "accept-resign", fromPeer: "peer-b", senderName: "bob"))
        #expect(restarted.matches["resign01"]?.state.outcome == .draw(reason: .drawAgreement))
        #expect(restarted.ratingProfile.stats(for: .rapid).draws == 1)
        #expect(restarted.ratingProfile.stats(for: .rapid).losses == 0)
    }

    @Test("History restore rebuilds an unanswered local challenge")
    @MainActor
    func historyRestoreRebuildsUnansweredLocalChallenge() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.local-invite.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        let packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)] = [
            (
                raw: ChessWireMessage(t: .invite, g: "local001", tc: 600, inc: 0, col: "w", elo: 1400).encode()!,
                messageID: "invite-local",
                peerKey: "peer-a",
                senderName: "me",
                isLocal: true
            )
        ]
        manager.restoreHistoricalPackets(packets)
        #expect(manager.matches["local001"]?.status == .awaitingAccept)
        let accept = ChessWireMessage(t: .accept, g: "local001", elo: 1500).encode()!
        #expect(manager.handleIncomingMessage(accept, messageID: "accept-local", fromPeer: "peer-a", senderName: "alice"))
        #expect(manager.matches["local001"]?.status == .active)
    }

    @Test("Crossed resignations settle as a draw")
    @MainActor
    func crossedResignationsSettleAsADraw() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.crossed-resign.\(UUID().uuidString)")!
        let local = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        local.onSendWireMessage = { _, _ in }
        let invite = ChessWireMessage(t: .invite, g: "bothres1", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(local.handleIncomingMessage(invite, messageID: "invite-both", fromPeer: "peer-b", senderName: "bob"))
        local.acceptInvite(gameId: "bothres1")
        local.resign(in: "bothres1")
        #expect(local.matches["bothres1"]?.state.outcome == .win(winner: .white, reason: .resignation))
        let remoteResign = ChessWireMessage(t: .resign, g: "bothres1", ply: 0).encode()!
        #expect(local.handleIncomingMessage(remoteResign, messageID: "resign-both", fromPeer: "peer-b", senderName: "bob"))
        #expect(local.matches["bothres1"]?.state.outcome == .draw(reason: .drawAgreement))
        #expect(local.ratingProfile.stats(for: .rapid).draws == 1)
        #expect(local.ratingProfile.stats(for: .rapid).losses == 0)
    }

    @Test("A delayed move after a crossed resignation clears the prune marker")
    @MainActor
    func delayedMoveClearsCrossedResignationMarker() {
        let defaults = UserDefaults(suiteName: "bitchat.chess.implicit-decline.\(UUID().uuidString)")!
        let manager = ChessSessionManager(ratingStore: FideRatingStore(defaults: defaults))
        manager.onSendWireMessage = { _, _ in }
        for index in 0..<105 {
            let gameId = String(format: "move%03d", index)
            let invite = ChessWireMessage(t: .invite, g: gameId, tc: 600, inc: 0, col: "w", elo: 1400).encode()!
            #expect(manager.handleIncomingMessage(invite, messageID: "invite-\(index)", fromPeer: "peer-b", senderName: "bob"))
            manager.acceptInvite(gameId: gameId)
            manager.offerDraw(in: gameId)
            manager.resign(in: gameId)
            let move = ChessWireMessage(t: .move, g: gameId, ply: 1, u: "e2e4", ms: 590_000).encode()!
            #expect(manager.handleIncomingMessage(move, messageID: "move-\(index)", fromPeer: "peer-b", senderName: "bob"))
            #expect(manager.matches[gameId]?.status == .finished)
        }
        let pending = ChessWireMessage(t: .invite, g: "keep-me", tc: 600, inc: 0, col: "w", elo: 1400).encode()!
        #expect(manager.handleIncomingMessage(pending, messageID: "invite-keep", fromPeer: "peer-b", senderName: "bob"))
        #expect(manager.matches.count == 101)
        #expect(manager.matches["move000"] == nil)
        #expect(manager.matches["keep-me"]?.status == .incomingInvite)
    }
}
