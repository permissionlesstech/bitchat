//
// ChessSessionManager.swift
// bitchat
//
// Manages active and recent BLE mesh / offline chess matches, clocks,
// pending invites, and persistent FIDE Elo ratings.
//

import Foundation
import Observation

public enum ChessMatchStatus: String, Codable, Hashable, Sendable {
    case awaitingAccept
    case incomingInvite
    case active
    case finished
    case declined
}

public struct ChessMatchSession: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var peerKey: String
    public var opponentName: String
    public var opponentRating: Int
    public let localColor: ChessColor
    public let timeControl: ChessTimeControl
    public let isComputerGame: Bool
    public let aiDifficulty: ChessAIDifficulty?
    public var status: ChessMatchStatus
    public var state: ChessGameState
    public var whiteRemainingMs: Int
    public var blackRemainingMs: Int
    public var lastClockTickAt: Date?
    public var incomingDrawOfferPly: Int?
    public var outgoingDrawOfferPly: Int?
    public var ratingApplied: Bool
    public var localRatingUpdate: FideRatingUpdate?
    public var updatedAt: Date

    public var isLocalTurn: Bool {
        status == .active && !state.outcome.isFinished && state.activeColor == localColor
    }
}

@MainActor
@Observable
public final class ChessSessionManager {
    public static let shared = ChessSessionManager()

    public var ratingProfile: FideRatingProfile
    public var matches: [String: ChessMatchSession] = [:]
    public var activeMatchID: String?
    private let ratingStore: FideRatingStore
    private var clockTask: Task<Void, Never>?
    private var processedMessageIDs: Set<String> = []

    private func processedMessageKey(peerKey: String, messageID: String) -> String {
        "\(peerKey)\u{1f}\(messageID)"
    }
    private var pendingEarlyMoveByGameID: [String: ChessWireMessage] = [:]
    private var pendingDrawOfferByGameID: [String: Int] = [:]
    private var pendingResignByGameID: [String: Int] = [:]
    private var pendingTimeoutByGameID: [String: ChessColor] = [:]
    private var crossedResignOfferByGameID: [String: Int] = [:]
    private var localDrawAcceptByGameID: [String: Int] = [:]
    private var restoredSourceByGameID: [String: ChessMatchSession] = [:]
    private var ratingBaseline: FideRatingProfile
    private var ratingEvents: [(gameId: String, category: ChessRatingCategory, opponentRating: Int, score: Double)] = []

    private static let minValidRating = 100
    private static let maxValidRating = 4_000
    private static let maxValidClockMs = ChessTimeControl.maxInitialSeconds * 1000
    private static let maxPendingInvitesPerPeer = 10
    private static let maxRetainedMatches = 100

    private func pruneMatchesIfNeeded() {
        guard matches.count > Self.maxRetainedMatches else { return }
        pruneFinishedMatches(allowingDrawAcceptMarkers: false)
        if matches.count > Self.maxRetainedMatches {
            pruneFinishedMatches(allowingDrawAcceptMarkers: true)
        }
    }

    private func pruneFinishedMatches(allowingDrawAcceptMarkers: Bool) {
        let removable = matches.values
            .filter { $0.status == .declined || $0.status == .finished }
            .filter {
                // Unresolved crossed resignations stay until a delayed draw
                // accept can still rewrite the recorded loss.
                crossedResignOfferByGameID[$0.id] == nil
                    && (allowingDrawAcceptMarkers || localDrawAcceptByGameID[$0.id] == nil)
            }
            .sorted { $0.updatedAt < $1.updatedAt }
        var overflow = matches.count - Self.maxRetainedMatches
        for item in removable where overflow > 0 {
            matches.removeValue(forKey: item.id)
            localDrawAcceptByGameID.removeValue(forKey: item.id)
            overflow -= 1
        }
        persistCorrectionJournal()
    }

    private static func clampRating(_ raw: Int?) -> Int {
        guard let raw else { return FideRatingCalculator.initialRating }
        return min(maxValidRating, max(minValidRating, raw))
    }

    private static func clampClockMs(_ raw: Int) -> Int {
        min(maxValidClockMs, max(0, raw))
    }

    /// Clears all in-memory and persisted chess state (for emergency panic wipe).
    public func resetAllData() {
        clockTask?.cancel()
        clockTask = nil
        matches.removeAll()
        activeMatchID = nil
        processedMessageIDs.removeAll()
        pendingEarlyMoveByGameID.removeAll()
        pendingDrawOfferByGameID.removeAll()
        pendingResignByGameID.removeAll()
        pendingTimeoutByGameID.removeAll()
        crossedResignOfferByGameID.removeAll()
        localDrawAcceptByGameID.removeAll()
        restoredSourceByGameID.removeAll()
        onSendWireMessage = nil
        ratingStore.clear()
        ratingProfile = FideRatingProfile()
        ratingBaseline = ratingProfile
        ratingEvents.removeAll()
    }

    /// Identity-bearing match rows follow the same persistence gate as private
    /// history. Aggregate ratings stay in the rating profile either way.
    /// Isolated test stores skip the app privacy gate.
    private func correctionJournalMayPersist(peerKey: String?) -> Bool {
        if ratingStore.usesStandardDefaults {
            guard PrivacyModeSettings.persistPrivateHistory else { return false }
        }
        guard let peerKey else { return true }
        return peerAllowsPersistedHistory?(peerKey) ?? true
    }

    /// Optional per-chat RAM-only check. Nil means only the global history setting applies.
    public var peerAllowsPersistedHistory: ((String) -> Bool)?

    public func clearPersistedCorrectionJournal() {
        ratingStore.clearCorrectionJournal()
    }

    /// Rewrites the saved correction journal after a chat's retention changes.
    public func refreshPersistedCorrectionJournal() {
        persistCorrectionJournal()
    }

    /// Drops journal rows that the current privacy gate no longer allows.
    public func dropUnpersistedCorrectionJournalRows() {
        let blocked = matches.values.filter { !correctionJournalMayPersist(peerKey: $0.peerKey) }.map(\.id)
        for id in blocked {
            matches.removeValue(forKey: id)
            crossedResignOfferByGameID.removeValue(forKey: id)
            localDrawAcceptByGameID.removeValue(forKey: id)
        }
        persistCorrectionJournal()
    }

    private func restoreCorrectionJournal() {
        guard let journal = ratingStore.loadCorrectionJournal() else { return }
        if ratingStore.usesStandardDefaults && !PrivacyModeSettings.persistPrivateHistory {
            ratingStore.clearCorrectionJournal()
            return
        }
        ratingBaseline = journal.ratingBaseline
        ratingEvents = journal.ratingEvents.map {
            (gameId: $0.gameId, category: $0.category, opponentRating: $0.opponentRating, score: $0.score)
        }
        crossedResignOfferByGameID = journal.crossedResignOfferByGameID
        localDrawAcceptByGameID = journal.localDrawAcceptByGameID
        for session in journal.matches where correctionJournalMayPersist(peerKey: session.peerKey) {
            matches[session.id] = session
        }
    }

    private func persistCorrectionJournal() {
        if ratingStore.usesStandardDefaults && !PrivacyModeSettings.persistPrivateHistory {
            ratingStore.clearCorrectionJournal()
            return
        }
        let pendingIDs = Set(crossedResignOfferByGameID.keys).union(localDrawAcceptByGameID.keys)
        let persistableMatches = pendingIDs.compactMap { id -> ChessMatchSession? in
            guard let session = matches[id], correctionJournalMayPersist(peerKey: session.peerKey) else { return nil }
            return session
        }
        let persistableIDs = Set(persistableMatches.map(\.id))
        let journal = ChessCorrectionJournal(
            ratingBaseline: ratingBaseline,
            ratingEvents: ratingEvents.map {
                ChessRatingEventRecord(
                    gameId: $0.gameId,
                    category: $0.category,
                    opponentRating: $0.opponentRating,
                    score: $0.score
                )
            },
            crossedResignOfferByGameID: crossedResignOfferByGameID.filter { persistableIDs.contains($0.key) },
            localDrawAcceptByGameID: localDrawAcceptByGameID.filter { persistableIDs.contains($0.key) },
            matches: persistableMatches
        )
        ratingStore.saveCorrectionJournal(journal)
    }

    private func isProvisionalDraw(_ session: ChessMatchSession) -> Bool {
        guard let acceptedPly = localDrawAcceptByGameID[session.id] else { return false }
        guard case .draw(let reason) = session.state.outcome, reason == .drawAgreement else { return false }
        return session.status == .finished && session.state.moveHistory.count == acceptedPly
    }

    private func overrideProvisionalDraw(_ session: ChessMatchSession, applyOutcome: (ChessGameState) -> ChessGameState) {
        localDrawAcceptByGameID.removeValue(forKey: session.id)
        var replaced = session
        replaced.state.outcome = .ongoing
        replaced.state = applyOutcome(replaced.state)
        replaced.ratingApplied = false
        replaced.localRatingUpdate = nil
        replaced.status = .active
        finalizeSession(&replaced)
        matches[session.id] = replaced
        rebuildRatingsFromEvents()
        persistCorrectionJournal()
    }

    /// Migrates chess sessions when a private chat alias changes across BLE/Nostr transports.
    public func migratePeerKey(from oldPeerKey: String, to newPeerKey: String) {
        guard oldPeerKey != newPeerKey else { return }
        for (id, var session) in matches where session.peerKey == oldPeerKey {
            session.peerKey = newPeerKey
            matches[id] = session
        }
        for (id, var session) in restoredSourceByGameID where session.peerKey == oldPeerKey {
            session.peerKey = newPeerKey
            restoredSourceByGameID[id] = session
        }
        let oldPrefix = "\(oldPeerKey)\u{1f}"
        let migrated = processedMessageIDs.filter { $0.hasPrefix(oldPrefix) }
        for key in migrated {
            processedMessageIDs.remove(key)
            let messageID = String(key.dropFirst(oldPrefix.count))
            processedMessageIDs.insert(processedMessageKey(peerKey: newPeerKey, messageID: messageID))
        }
        persistCorrectionJournal()
    }

    /// Closure wired by the app to send a private message to a peer key.
    public var onSendWireMessage: ((String, String) -> Void)?

    public init(ratingStore: FideRatingStore = FideRatingStore()) {
        self.ratingStore = ratingStore
        let loaded = ratingStore.load()
        self.ratingProfile = loaded
        self.ratingBaseline = loaded
        restoreCorrectionJournal()
    }

    public func matches(forPeer peerKey: String) -> [ChessMatchSession] {
        matches.values
            .filter { $0.peerKey == peerKey }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public var allMatchesSorted: [ChessMatchSession] {
        matches.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func activeMatch(forPeer peerKey: String) -> ChessMatchSession? {
        matches(forPeer: peerKey).first { $0.status == .active || $0.status == .incomingInvite || $0.status == .awaitingAccept }
    }

    public func pendingInviteCount(forPeer peerKey: String) -> Int {
        matches.values.filter { $0.peerKey == peerKey && $0.status == .incomingInvite }.count
    }

    // MARK: - Outgoing Actions

    @discardableResult
    public func sendChallenge(
        toPeer peerKey: String,
        opponentName: String,
        timeControl: ChessTimeControl,
        colorPreference: ChessColorPreference
    ) -> ChessMatchSession {
        let gameId = UUID().uuidString.prefix(8).lowercased()
        let resolvedColor = ChessWireMessage.resolveChallengerColor(preference: colorPreference, gameId: String(gameId))
        let myStats = ratingProfile.stats(for: timeControl.category)
        let initialMs = timeControl.initialSeconds * 1000

        let session = ChessMatchSession(
            id: String(gameId),
            peerKey: peerKey,
            opponentName: opponentName,
            opponentRating: FideRatingCalculator.initialRating,
            localColor: resolvedColor,
            timeControl: timeControl,
            isComputerGame: false,
            aiDifficulty: nil,
            status: .awaitingAccept,
            state: ChessGameState(),
            whiteRemainingMs: initialMs,
            blackRemainingMs: initialMs,
            lastClockTickAt: nil,
            incomingDrawOfferPly: nil,
            outgoingDrawOfferPly: nil,
            ratingApplied: false,
            localRatingUpdate: nil,
            updatedAt: Date()
        )
        matches[session.id] = session
        activeMatchID = session.id
        pruneMatchesIfNeeded()

        let msg = ChessWireMessage(
            t: .invite,
            g: session.id,
            tc: timeControl.initialSeconds,
            inc: timeControl.incrementSeconds,
            col: colorPreference.rawValue,
            elo: myStats.rating,
            gms: myStats.gamesPlayed,
            pk: myStats.peakRating
        )
        send(msg, to: peerKey)
        return session
    }

    @discardableResult
    public func startComputerMatch(
        timeControl: ChessTimeControl,
        colorPreference: ChessColorPreference,
        difficulty: ChessAIDifficulty
    ) -> ChessMatchSession {
        let gameId = "cpu-\(UUID().uuidString.prefix(8).lowercased())"
        let resolvedColor = ChessWireMessage.resolveChallengerColor(preference: colorPreference, gameId: gameId)
        let initialMs = timeControl.initialSeconds * 1000

        let session = ChessMatchSession(
            id: gameId,
            peerKey: "computer",
            opponentName: "Computer (\(difficulty.rawValue))",
            opponentRating: difficulty.displayRating,
            localColor: resolvedColor,
            timeControl: timeControl,
            isComputerGame: true,
            aiDifficulty: difficulty,
            status: .active,
            state: ChessGameState(),
            whiteRemainingMs: initialMs,
            blackRemainingMs: initialMs,
            lastClockTickAt: Date(),
            incomingDrawOfferPly: nil,
            outgoingDrawOfferPly: nil,
            ratingApplied: false,
            localRatingUpdate: nil,
            updatedAt: Date()
        )
        matches[session.id] = session
        activeMatchID = session.id
        pruneMatchesIfNeeded()
        ensureClockRunning()

        if session.localColor == .black {
            scheduleComputerMove(for: session.id)
        }
        return session
    }

    public func acceptInvite(gameId: String) {
        guard var session = matches[gameId], session.status == .incomingInvite else { return }
        session.status = .active
        session.lastClockTickAt = Date()
        session.updatedAt = Date()
        matches[gameId] = session
        activeMatchID = gameId
        ensureClockRunning()

        let myStats = ratingProfile.stats(for: session.timeControl.category)
        let msg = ChessWireMessage(
            t: .accept,
            g: gameId,
            elo: myStats.rating,
            gms: myStats.gamesPlayed,
            pk: myStats.peakRating
        )
        send(msg, to: session.peerKey)
    }

    public func declineInvite(gameId: String) {
        guard var session = matches[gameId], session.status == .incomingInvite else { return }
        session.status = .declined
        session.updatedAt = Date()
        matches[gameId] = session
        send(ChessWireMessage(t: .decline, g: gameId), to: session.peerKey)
    }

    @discardableResult
    public func makeLocalMove(_ move: ChessMove, in gameId: String) -> Bool {
        guard var session = matches[gameId], session.isLocalTurn else { return false }

        let now = Date()
        applyElapsedClock(&session, until: now)
        if session.state.outcome.isFinished {
            matches[gameId] = session
            return false
        }

        guard let nextState = session.state.applying(move) else { return false }
        if !session.timeControl.isUnlimited {
            let incMs = session.timeControl.incrementSeconds * 1000
            if session.localColor == .white {
                session.whiteRemainingMs += incMs
            } else {
                session.blackRemainingMs += incMs
            }
        }
        session.state = nextState
        session.lastClockTickAt = now
        session.incomingDrawOfferPly = nil
        session.updatedAt = now

        if nextState.outcome.isFinished {
            finalizeSession(&session)
        }
        matches[gameId] = session

        if !session.isComputerGame {
            let remaining = session.localColor == .white ? session.whiteRemainingMs : session.blackRemainingMs
            let msg = ChessWireMessage(
                t: .move,
                g: gameId,
                ply: nextState.moveHistory.count,
                u: move.uci,
                ms: remaining
            )
            send(msg, to: session.peerKey)
        } else if !nextState.outcome.isFinished {
            scheduleComputerMove(for: gameId)
        }
        return true
    }

    public func offerDraw(in gameId: String) {
        guard var session = matches[gameId], session.status == .active, !session.state.outcome.isFinished else { return }
        let now = Date()
        applyElapsedClock(&session, until: now)
        if session.status == .finished {
            matches[gameId] = session
            return
        }
        guard session.outgoingDrawOfferPly == nil else { return }
        let ply = session.state.moveHistory.count
        session.outgoingDrawOfferPly = ply
        session.updatedAt = Date()
        matches[gameId] = session
        if session.isComputerGame {
            // Computer accepts draw only if behind or equal in material
            let cpuAdv = session.state.materialAdvantage(for: session.localColor.opposite)
            if cpuAdv <= 0 {
                session.state = session.state.agreedDraw()
                session.outgoingDrawOfferPly = nil
                finalizeSession(&session)
                matches[gameId] = session
            } else {
                session.outgoingDrawOfferPly = nil
                matches[gameId] = session
            }
        } else {
            send(ChessWireMessage(t: .drawOffer, g: gameId, ply: ply), to: session.peerKey)
        }
    }

    public func respondToDrawOffer(in gameId: String, accept: Bool) {
        guard var session = matches[gameId], let offeredPly = session.incomingDrawOfferPly else { return }
        let now = Date()
        applyElapsedClock(&session, until: now)
        if session.status == .finished {
            session.incomingDrawOfferPly = nil
            matches[gameId] = session
            return
        }
        session.incomingDrawOfferPly = nil
        if accept {
            if !session.isComputerGame {
                localDrawAcceptByGameID[gameId] = session.state.moveHistory.count
            }
            session.state = session.state.agreedDraw()
            finalizeSession(&session)
            matches[gameId] = session
            persistCorrectionJournal()
            if !session.isComputerGame {
                send(ChessWireMessage(t: .drawAccept, g: gameId, ply: offeredPly), to: session.peerKey)
            }
        } else {
            session.updatedAt = Date()
            matches[gameId] = session
            if !session.isComputerGame {
                send(ChessWireMessage(t: .drawDecline, g: gameId, ply: offeredPly), to: session.peerKey)
            }
        }
    }

    public func resign(in gameId: String) {
        guard var session = matches[gameId], session.status == .active, !session.state.outcome.isFinished else { return }
        if !session.isComputerGame, let pendingOfferPly = session.outgoingDrawOfferPly {
            crossedResignOfferByGameID[gameId] = pendingOfferPly
        }
        session.state = session.state.resigned(by: session.localColor)
        finalizeSession(&session)
        matches[gameId] = session
        persistCorrectionJournal()
        if !session.isComputerGame {
            send(ChessWireMessage(t: .resign, g: gameId, ply: session.state.moveHistory.count), to: session.peerKey)
        }
    }

    @discardableResult
    public func requestRematch(from gameId: String) -> ChessMatchSession? {
        guard let old = matches[gameId] else { return nil }
        let swappedPref: ChessColorPreference = old.localColor == .white ? .black : .white
        if old.isComputerGame {
            return startComputerMatch(
                timeControl: old.timeControl,
                colorPreference: swappedPref,
                difficulty: old.aiDifficulty ?? .intermediate
            )
        }
        return sendChallenge(
            toPeer: old.peerKey,
            opponentName: old.opponentName,
            timeControl: old.timeControl,
            colorPreference: swappedPref
        )
    }

    // MARK: - Incoming Wire Protocol Handler

    @discardableResult
    public func handleIncomingMessage(
        _ raw: String,
        messageID: String? = nil,
        fromPeer peerKey: String,
        senderName: String
    ) -> Bool {
        if let messageID, !processedMessageIDs.insert(processedMessageKey(peerKey: peerKey, messageID: messageID)).inserted {
            return false
        }
        guard let wire = ChessWireMessage.decode(raw) else { return false }
        let now = Date()

        switch wire.t {
        case .invite:
            guard matches[wire.g] == nil else { return true }
            let pendingFromPeer = matches.values.filter { $0.peerKey == peerKey && $0.status == .incomingInvite }.count
            guard pendingFromPeer < Self.maxPendingInvitesPerPeer else { return true }
            pruneMatchesIfNeeded()
            let tc = ChessTimeControl(initialSeconds: wire.tc ?? 600, incrementSeconds: wire.inc ?? 0)
            let pref = ChessColorPreference(rawValue: wire.col ?? "r") ?? .random
            let challengerColor = ChessWireMessage.resolveChallengerColor(preference: pref, gameId: wire.g)
            let localColor = challengerColor.opposite
            let initialMs = tc.initialSeconds * 1000
            let session = ChessMatchSession(
                id: wire.g,
                peerKey: peerKey,
                opponentName: senderName,
                opponentRating: Self.clampRating(wire.elo),
                localColor: localColor,
                timeControl: tc,
                isComputerGame: false,
                aiDifficulty: nil,
                status: .incomingInvite,
                state: ChessGameState(),
                whiteRemainingMs: initialMs,
                blackRemainingMs: initialMs,
                lastClockTickAt: nil,
                incomingDrawOfferPly: nil,
                outgoingDrawOfferPly: nil,
                ratingApplied: false,
                localRatingUpdate: nil,
                updatedAt: now
            )
            matches[session.id] = session

        case .accept:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey,
                  session.status == .awaitingAccept else { return true }
            if wire.elo != nil { session.opponentRating = Self.clampRating(wire.elo) }
            session.status = .active
            session.lastClockTickAt = now
            session.updatedAt = now
            matches[wire.g] = session
            ensureClockRunning()
            if let buffered = pendingEarlyMoveByGameID.removeValue(forKey: wire.g) {
                applyInboundMove(buffered, toGameID: wire.g, peerKey: peerKey, now: now)
            }
            if var postAccept = matches[wire.g],
               postAccept.status == .active,
               let pendingOfferPly = pendingDrawOfferByGameID[wire.g],
               postAccept.state.moveHistory.count >= pendingOfferPly {
                pendingDrawOfferByGameID.removeValue(forKey: wire.g)
                postAccept.incomingDrawOfferPly = pendingOfferPly
                matches[wire.g] = postAccept
            }
            if var postAccept = matches[wire.g],
               postAccept.status == .active,
               let pendingResignPly = pendingResignByGameID[wire.g],
               postAccept.state.moveHistory.count >= pendingResignPly {
                pendingResignByGameID.removeValue(forKey: wire.g)
                postAccept.state = postAccept.state.resigned(by: postAccept.localColor.opposite)
                finalizeSession(&postAccept)
                matches[wire.g] = postAccept
            }
            if var postAccept = matches[wire.g],
               postAccept.status == .active,
               let pendingTimeoutLoser = pendingTimeoutByGameID.removeValue(forKey: wire.g) {
                postAccept.state = postAccept.state.timedOut(loser: pendingTimeoutLoser)
                finalizeSession(&postAccept)
                matches[wire.g] = postAccept
            }

        case .decline:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey,
                  session.status == .awaitingAccept else { return true }
            session.status = .declined
            session.updatedAt = now
            pendingEarlyMoveByGameID.removeValue(forKey: wire.g)
            pendingResignByGameID.removeValue(forKey: wire.g)
            pendingTimeoutByGameID.removeValue(forKey: wire.g)
            matches[wire.g] = session

        case .move:
            if let session = matches[wire.g],
               session.peerKey == peerKey,
               session.status == .awaitingAccept,
               wire.ply == 1 {
                pendingEarlyMoveByGameID[wire.g] = wire
                return true
            }
            applyInboundMove(wire, toGameID: wire.g, peerKey: peerKey, now: now)

        case .drawOffer:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey else { return true }
            let currentPly = session.state.moveHistory.count
            let offerPly = wire.ply ?? currentPly
            guard offerPly >= 0 else { return true }
            if session.status == .awaitingAccept || offerPly > currentPly {
                // Buffer draw offers arriving before acceptance or ahead of their prerequisite move.
                pendingDrawOfferByGameID[wire.g] = max(pendingDrawOfferByGameID[wire.g] ?? -1, offerPly)
                return true
            }
            guard session.status == .active else { return true }
            // Reject stale/out-of-order offers if the recipient (local player) already moved since offerPly.
            let recipientMoved = (offerPly..<currentPly).contains { ply in
                let mover: ChessColor = (ply % 2 == 0) ? .white : .black
                return mover == session.localColor
            }
            guard !recipientMoved else { return true }
            session.incomingDrawOfferPly = offerPly
            session.updatedAt = now
            matches[wire.g] = session

        case .drawAccept:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey else { return true }
            if session.status == .finished,
               let offeredPly = crossedResignOfferByGameID[wire.g],
               (wire.ply == nil || (wire.ply ?? -1) >= offeredPly) {
                crossedResignOfferByGameID.removeValue(forKey: wire.g)
                session.ratingApplied = false
                session.localRatingUpdate = nil
                session.state.outcome = .ongoing
                session.state = session.state.agreedDraw()
                session.incomingDrawOfferPly = nil
                session.outgoingDrawOfferPly = nil
                finalizeSession(&session)
                matches[wire.g] = session
                rebuildRatingsFromEvents()
                persistCorrectionJournal()
                return true
            }
            guard session.status == .active,
                  let offeredPly = session.outgoingDrawOfferPly else { return true }
            if let wirePly = wire.ply, wirePly < offeredPly { return true }
            session.state = session.state.agreedDraw()
            session.incomingDrawOfferPly = nil
            session.outgoingDrawOfferPly = nil
            finalizeSession(&session)
            matches[wire.g] = session

        case .drawDecline:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey else { return true }
            if let offeredPly = crossedResignOfferByGameID[wire.g] {
                if let wirePly = wire.ply, wirePly != offeredPly { return true }
                crossedResignOfferByGameID.removeValue(forKey: wire.g)
                persistCorrectionJournal()
                return true
            }
            guard session.status == .active,
                  let offeredPly = session.outgoingDrawOfferPly else { return true }
            if let wirePly = wire.ply, wirePly != offeredPly { return true }
            session.outgoingDrawOfferPly = nil
            session.updatedAt = now
            matches[wire.g] = session

        case .resign:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey else { return true }
            if session.status == .awaitingAccept {
                pendingResignByGameID[wire.g] = wire.ply ?? 0
                return true
            }
            if session.status == .finished,
               case .win(let winner, let reason) = session.state.outcome,
               reason == .resignation,
               winner == session.localColor.opposite {
                // Both players resigned before seeing the other packet. A draw
                // is the only result both sides can record.
                session.state.outcome = .ongoing
                session.state = session.state.agreedDraw()
                session.ratingApplied = false
                session.localRatingUpdate = nil
                finalizeSession(&session)
                matches[wire.g] = session
                rebuildRatingsFromEvents()
                persistCorrectionJournal()
                return true
            }
            guard session.status == .active else { return true }
            let currentPly = session.state.moveHistory.count
            if let resignPly = wire.ply, resignPly > currentPly {
                // Defer resignation adjudication until prerequisite moves arrive.
                pendingResignByGameID[wire.g] = resignPly
                return true
            }
            session.state = session.state.resigned(by: session.localColor.opposite)
            finalizeSession(&session)
            matches[wire.g] = session

        case .timeout:
            guard var session = matches[wire.g],
                  session.peerKey == peerKey,
                  let loser = ChessColor(rawValue: wire.loser ?? ""),
                  loser == session.localColor.opposite else { return true }
            if session.status == .awaitingAccept {
                pendingTimeoutByGameID[wire.g] = loser
                return true
            }
            if isProvisionalDraw(session) {
                overrideProvisionalDraw(session) { $0.timedOut(loser: loser) }
                return true
            }
            guard session.status == .active else { return true }
            session.state = session.state.timedOut(loser: loser)
            finalizeSession(&session)
            matches[wire.g] = session

        case .rematch:
            guard let existing = matches[wire.g] ?? restoredSourceByGameID[wire.g],
                  existing.peerKey == peerKey else { return true }
            let pendingFromPeer = matches.values.filter { $0.peerKey == peerKey && $0.status == .incomingInvite }.count
            guard pendingFromPeer < Self.maxPendingInvitesPerPeer else { return true }
            pruneMatchesIfNeeded()
            let newId = String(wire.ng ?? String(UUID().uuidString.prefix(8).lowercased()))
            guard matches[newId] == nil else { return true }
            let tc = ChessTimeControl(initialSeconds: wire.tc ?? 600, incrementSeconds: wire.inc ?? 0)
            let localColor: ChessColor = existing.localColor.opposite
            let initialMs = tc.initialSeconds * 1000
            let session = ChessMatchSession(
                id: newId,
                peerKey: peerKey,
                opponentName: senderName,
                opponentRating: Self.clampRating(wire.elo),
                localColor: localColor,
                timeControl: tc,
                isComputerGame: false,
                aiDifficulty: nil,
                status: .incomingInvite,
                state: ChessGameState(),
                whiteRemainingMs: initialMs,
                blackRemainingMs: initialMs,
                lastClockTickAt: nil,
                incomingDrawOfferPly: nil,
                outgoingDrawOfferPly: nil,
                ratingApplied: false,
                localRatingUpdate: nil,
                updatedAt: now
            )
            matches[session.id] = session
        }
        return true
    }

    /// Rebuilds unresolved incoming invitations from retained private history.
    /// Local accept and decline packets settle an invitation without replaying
    /// the rest of the game, resending packets, or applying ratings again.
    public func restoreHistoricalPackets(
        _ packets: [(raw: String, messageID: String, peerKey: String, senderName: String, isLocal: Bool)]
    ) {
        var locallyOfferedGameIDs = Set<String>()
        var answeredGameIDs = Set<String>()
        for packet in packets {
            guard let wire = ChessWireMessage.decode(packet.raw) else { continue }
            if packet.isLocal && (wire.t == .invite || wire.t == .rematch) {
                locallyOfferedGameIDs.insert(wire.t == .rematch ? (wire.ng ?? wire.g) : wire.g)
            }
        }
        for packet in packets {
            guard let wire = ChessWireMessage.decode(packet.raw) else { continue }
            if wire.t == .accept || wire.t == .decline,
               packet.isLocal || locallyOfferedGameIDs.contains(wire.g) {
                answeredGameIDs.insert(wire.g)
            }
        }
        // Cache answered sources before any rematch is dispatched. Retained
        // history is timestamp-ordered, so a rematch can appear before the
        // invitation it depends on when the local clock is ahead.
        var cachedAnotherSource = true
        while cachedAnotherSource {
            cachedAnotherSource = false
            for packet in packets {
                guard let wire = ChessWireMessage.decode(packet.raw) else { continue }
                let restoredID = wire.t == .rematch ? (wire.ng ?? wire.g) : wire.g
                guard (wire.t == .invite || wire.t == .rematch),
                      answeredGameIDs.contains(restoredID),
                      restoredSourceByGameID[restoredID] == nil else { continue }
                rememberRestoredSource(
                    wire,
                    gameID: restoredID,
                    peerKey: packet.peerKey,
                    senderName: packet.senderName,
                    isLocal: packet.isLocal
                )
                if restoredSourceByGameID[restoredID] != nil {
                    cachedAnotherSource = true
                }
            }
        }
        // Unanswered local challenges are skipped below because they are local
        // packets. Rebuild them as awaitingAccept before peer responses so a
        // later accept still lands.
        for packet in packets where packet.isLocal {
            guard let wire = ChessWireMessage.decode(packet.raw) else { continue }
            guard wire.t == .invite || wire.t == .rematch else { continue }
            let restoredID = wire.t == .rematch ? (wire.ng ?? wire.g) : wire.g
            guard !answeredGameIDs.contains(restoredID), matches[restoredID] == nil else { continue }
            restoreLocalChallenge(
                wire,
                gameID: restoredID,
                peerKey: packet.peerKey,
                opponentName: packet.senderName
            )
        }
        for packet in packets {
            if let wire = ChessWireMessage.decode(packet.raw) {
                let restoredID = wire.t == .rematch ? (wire.ng ?? wire.g) : wire.g
                if (wire.t == .invite || wire.t == .rematch) && answeredGameIDs.contains(restoredID) {
                    continue
                }
            }
            guard !packet.isLocal else { continue }
            handleIncomingMessage(
                packet.raw,
                messageID: packet.messageID,
                fromPeer: packet.peerKey,
                senderName: packet.senderName
            )
        }
    }

    private func restoreLocalChallenge(
        _ wire: ChessWireMessage,
        gameID: String,
        peerKey: String,
        opponentName: String
    ) {
        let timeControl: ChessTimeControl
        let localColor: ChessColor
        if wire.t == .invite {
            timeControl = ChessTimeControl(initialSeconds: wire.tc ?? 600, incrementSeconds: wire.inc ?? 0)
            let pref = ChessColorPreference(rawValue: wire.col ?? "r") ?? .random
            localColor = ChessWireMessage.resolveChallengerColor(preference: pref, gameId: wire.g)
        } else if let previous = matches[wire.g] ?? restoredSourceByGameID[wire.g] {
            timeControl = ChessTimeControl(initialSeconds: wire.tc ?? previous.timeControl.initialSeconds, incrementSeconds: wire.inc ?? previous.timeControl.incrementSeconds)
            localColor = previous.localColor.opposite
        } else {
            return
        }
        let initialMs = timeControl.initialSeconds * 1000
        matches[gameID] = ChessMatchSession(
            id: gameID,
            peerKey: peerKey,
            opponentName: opponentName,
            opponentRating: Self.clampRating(wire.elo),
            localColor: localColor,
            timeControl: timeControl,
            isComputerGame: false,
            aiDifficulty: nil,
            status: .awaitingAccept,
            state: ChessGameState(),
            whiteRemainingMs: initialMs,
            blackRemainingMs: initialMs,
            lastClockTickAt: nil,
            incomingDrawOfferPly: nil,
            outgoingDrawOfferPly: nil,
            ratingApplied: false,
            localRatingUpdate: nil,
            updatedAt: Date()
        )
    }

    /// Keeps color and peer metadata for an answered invitation so a later
    /// unanswered rematch can still restore without reopening the old game.
    private func rememberRestoredSource(
        _ wire: ChessWireMessage,
        gameID: String,
        peerKey: String,
        senderName: String,
        isLocal: Bool
    ) {
        let timeControl: ChessTimeControl
        let localColor: ChessColor
        if wire.t == .invite {
            timeControl = ChessTimeControl(initialSeconds: wire.tc ?? 600, incrementSeconds: wire.inc ?? 0)
            let pref = ChessColorPreference(rawValue: wire.col ?? "r") ?? .random
            let challengerColor = ChessWireMessage.resolveChallengerColor(preference: pref, gameId: wire.g)
            localColor = isLocal ? challengerColor : challengerColor.opposite
        } else if let previous = matches[wire.g] ?? restoredSourceByGameID[wire.g] {
            timeControl = ChessTimeControl(initialSeconds: wire.tc ?? 600, incrementSeconds: wire.inc ?? 0)
            localColor = previous.localColor.opposite
        } else {
            return
        }
        let initialMs = timeControl.initialSeconds * 1000
        restoredSourceByGameID[gameID] = ChessMatchSession(
            id: gameID,
            peerKey: peerKey,
            opponentName: senderName,
            opponentRating: Self.clampRating(wire.elo),
            localColor: localColor,
            timeControl: timeControl,
            isComputerGame: false,
            aiDifficulty: nil,
            status: .finished,
            state: ChessGameState(),
            whiteRemainingMs: initialMs,
            blackRemainingMs: initialMs,
            lastClockTickAt: nil,
            incomingDrawOfferPly: nil,
            outgoingDrawOfferPly: nil,
            ratingApplied: false,
            localRatingUpdate: nil,
            updatedAt: Date()
        )
    }

    private func rebuildRatingsFromEvents() {
        var next = ratingBaseline
        for event in ratingEvents {
            let update = next.recordResult(
                category: event.category,
                opponentRating: event.opponentRating,
                actualScore: event.score
            )
            if var session = matches[event.gameId] {
                session.ratingApplied = true
                session.localRatingUpdate = update
                matches[event.gameId] = session
            }
        }
        ratingProfile = next
        ratingStore.save(ratingProfile)
        persistCorrectionJournal()
    }

    private func applyInboundMove(_ wire: ChessWireMessage, toGameID gameId: String, peerKey: String, now: Date) {
        if var finished = matches[gameId],
           finished.peerKey == peerKey,
           finished.status == .finished,
           case .draw(let reason) = finished.state.outcome,
           reason == .drawAgreement,
           let acceptedPly = localDrawAcceptByGameID[gameId],
           finished.state.moveHistory.count == acceptedPly,
           let uci = wire.u,
           let move = ChessMove(uci: uci) {
            let expectedPly = finished.state.moveHistory.count + 1
            if let wirePly = wire.ply, wirePly != expectedPly { return }
            var probe = finished.state
            probe.outcome = .ongoing
            guard probe.activeColor != finished.localColor,
                  let nextState = probe.applying(move),
                  nextState.outcome.isFinished else { return }
            localDrawAcceptByGameID.removeValue(forKey: gameId)
            finished.state = nextState
            finished.ratingApplied = false
            finished.localRatingUpdate = nil
            finalizeSession(&finished)
            matches[gameId] = finished
            rebuildRatingsFromEvents()
            persistCorrectionJournal()
            return
        }
        if var finished = matches[gameId],
           finished.peerKey == peerKey,
           finished.status == .finished,
           crossedResignOfferByGameID[gameId] != nil,
           let uci = wire.u,
           let move = ChessMove(uci: uci) {
            let expectedPly = finished.state.moveHistory.count + 1
            if let wirePly = wire.ply, wirePly != expectedPly { return }
            var probe = finished.state
            probe.outcome = .ongoing
            guard probe.activeColor != finished.localColor,
                  probe.applying(move) != nil else { return }
            crossedResignOfferByGameID.removeValue(forKey: gameId)
            persistCorrectionJournal()
            pruneMatchesIfNeeded()
            return
        }
        guard var session = matches[gameId],
              session.peerKey == peerKey,
              session.status == .active,
              let uci = wire.u,
              let move = ChessMove(uci: uci) else { return }
        let expectedPly = session.state.moveHistory.count + 1
        if let wirePly = wire.ply, wirePly != expectedPly {
            return
        }
        guard session.state.activeColor != session.localColor,
              let nextState = session.state.applying(move) else { return }
        if let ms = wire.ms, !session.timeControl.isUnlimited {
            let safeMs = Self.clampClockMs(ms)
            if session.localColor == .white {
                session.blackRemainingMs = safeMs
            } else {
                session.whiteRemainingMs = safeMs
            }
        }
        session.state = nextState
        session.lastClockTickAt = now
        session.outgoingDrawOfferPly = nil
        session.updatedAt = now
        let newPly = nextState.moveHistory.count
        if let pendingOfferPly = pendingDrawOfferByGameID[gameId], newPly >= pendingOfferPly {
            pendingDrawOfferByGameID.removeValue(forKey: gameId)
            session.incomingDrawOfferPly = pendingOfferPly
        }
        if nextState.outcome.isFinished {
            pendingResignByGameID.removeValue(forKey: gameId)
            finalizeSession(&session)
        } else if let pendingResignPly = pendingResignByGameID[gameId], newPly >= pendingResignPly {
            pendingResignByGameID.removeValue(forKey: gameId)
            session.state = session.state.resigned(by: session.localColor.opposite)
            finalizeSession(&session)
        }
        matches[gameId] = session
        ensureClockRunning()
    }

    // MARK: - Internals

    private func send(_ msg: ChessWireMessage, to peerKey: String) {
        guard let encoded = msg.encode() else { return }
        onSendWireMessage?(encoded, peerKey)
    }

    private func finalizeSession(_ session: inout ChessMatchSession) {
        session.status = .finished
        session.lastClockTickAt = nil
        session.updatedAt = Date()
        guard !session.ratingApplied,
              !session.isComputerGame,
              let score = session.state.outcome.score(for: session.localColor) else { return }
        let event = (
            gameId: session.id,
            category: session.timeControl.category,
            opponentRating: session.opponentRating,
            score: score
        )
        if let index = ratingEvents.firstIndex(where: { $0.gameId == session.id }) {
            ratingEvents[index] = event
        } else {
            ratingEvents.append(event)
        }
        rebuildRatingsFromEvents()
        if let update = matches[session.id]?.localRatingUpdate {
            session.localRatingUpdate = update
        }
        session.ratingApplied = true
    }

    private func applyElapsedClock(_ session: inout ChessMatchSession, until now: Date) {
        guard session.status == .active,
              !session.timeControl.isUnlimited,
              !session.state.outcome.isFinished,
              let lastTick = session.lastClockTickAt else { return }
        let elapsedMs = max(0, Int(now.timeIntervalSince(lastTick) * 1000.0))
        let isAuthoritativeTurn = session.isComputerGame || session.state.activeColor == session.localColor
        if session.state.activeColor == .white {
            session.whiteRemainingMs = max(0, session.whiteRemainingMs - elapsedMs)
            if session.whiteRemainingMs == 0 && isAuthoritativeTurn {
                session.state = session.state.timedOut(loser: .white)
                finalizeSession(&session)
                if !session.isComputerGame {
                    send(ChessWireMessage(t: .timeout, g: session.id, loser: "w"), to: session.peerKey)
                }
            }
        } else {
            session.blackRemainingMs = max(0, session.blackRemainingMs - elapsedMs)
            if session.blackRemainingMs == 0 && isAuthoritativeTurn {
                session.state = session.state.timedOut(loser: .black)
                finalizeSession(&session)
                if !session.isComputerGame {
                    send(ChessWireMessage(t: .timeout, g: session.id, loser: "b"), to: session.peerKey)
                }
            }
        }
        session.lastClockTickAt = now
    }

    private func ensureClockRunning() {
        guard clockTask == nil else { return }
        clockTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                let now = Date()
                var anyActive = false
                for id in Array(self.matches.keys) {
                    guard var session = self.matches[id],
                          session.status == .active,
                          !session.state.outcome.isFinished else { continue }
                    anyActive = true
                    if !session.timeControl.isUnlimited {
                        self.applyElapsedClock(&session, until: now)
                        self.matches[id] = session
                    }
                }
                if !anyActive {
                    self.clockTask = nil
                    break
                }
            }
        }
    }

    private func scheduleComputerMove(for gameId: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self,
                  let initialSession = self.matches[gameId],
                  initialSession.isComputerGame,
                  initialSession.status == .active,
                  !initialSession.state.outcome.isFinished,
                  initialSession.state.activeColor != initialSession.localColor,
                  let difficulty = initialSession.aiDifficulty else { return }
            let stateSnapshot = initialSession.state
            let expectedPly = stateSnapshot.moveHistory.count
            let move = await Task.detached(priority: .userInitiated) {
                ChessAI.bestMove(in: stateSnapshot, difficulty: difficulty)
            }.value
            // Reload session after awaiting detached AI search to prevent overwriting resign/draw
            guard var session = self.matches[gameId],
                  session.isComputerGame,
                  session.status == .active,
                  !session.state.outcome.isFinished,
                  session.state.moveHistory.count == expectedPly,
                  session.state.activeColor != session.localColor,
                  let move else { return }
            let now = Date()
            self.applyElapsedClock(&session, until: now)
            if session.state.outcome.isFinished {
                self.matches[gameId] = session
                return
            }
            guard let nextState = session.state.applying(move) else { return }
            if !session.timeControl.isUnlimited {
                let incMs = session.timeControl.incrementSeconds * 1000
                let cpuColor = session.localColor.opposite
                if cpuColor == .white {
                    session.whiteRemainingMs += incMs
                } else {
                    session.blackRemainingMs += incMs
                }
            }
            session.state = nextState
            session.lastClockTickAt = now
            session.updatedAt = now
            if nextState.outcome.isFinished {
                self.finalizeSession(&session)
            }
            self.matches[gameId] = session
        }
    }
}
