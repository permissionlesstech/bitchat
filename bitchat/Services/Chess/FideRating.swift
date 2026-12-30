//
// FideRating.swift
// bitchat
//
// Official FIDE Elo rating regulations (March 2024):
//   - Initial rating / floor: 1400
//   - 400-point rating difference cap for expected score
//   - E = 1 / (1 + 10^(clamp(R_opp - R_self, -400, 400) / 400))
//   - K = 40 for players with < 30 rated games (while rating < 2300)
//   - K = 20 for players whose peak rating has never reached 2400
//   - K = 10 once a player's peak rating has reached 2400 (permanently)
//

import Foundation

public enum ChessRatingCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case bullet
    case blitz
    case rapid
    case classical

    public var displayName: String {
        switch self {
        case .bullet: return "Bullet"
        case .blitz: return "Blitz"
        case .rapid: return "Rapid"
        case .classical: return "Classical"
        }
    }
}

public struct ChessTimeControl: Codable, Hashable, Sendable, Identifiable {
    public let initialSeconds: Int
    public let incrementSeconds: Int

    public var id: String { "\(initialSeconds)+\(incrementSeconds)" }

    public static let maxInitialSeconds = 86_400
    public static let maxIncrementSeconds = 3_600

    public init(initialSeconds: Int, incrementSeconds: Int) {
        self.initialSeconds = min(Self.maxInitialSeconds, max(0, initialSeconds))
        self.incrementSeconds = min(Self.maxIncrementSeconds, max(0, incrementSeconds))
    }

    public var isUnlimited: Bool { initialSeconds == 0 }

    /// FIDE-aligned time control categories based on estimated 60-move game duration.
    public var category: ChessRatingCategory {
        if isUnlimited { return .classical }
        let estimatedTotalSeconds = initialSeconds + 60 * incrementSeconds
        if estimatedTotalSeconds < 180 { return .bullet }
        if estimatedTotalSeconds < 600 { return .blitz }
        if estimatedTotalSeconds < 3600 { return .rapid }
        return .classical
    }

    public var displayLabel: String {
        if isUnlimited { return "Unlimited" }
        let mins = initialSeconds / 60
        if incrementSeconds == 0 {
            return "\(mins) min"
        }
        return "\(mins) | \(incrementSeconds)"
    }

    public static let presets: [ChessTimeControl] = [
        ChessTimeControl(initialSeconds: 60, incrementSeconds: 0),
        ChessTimeControl(initialSeconds: 180, incrementSeconds: 0),
        ChessTimeControl(initialSeconds: 180, incrementSeconds: 2),
        ChessTimeControl(initialSeconds: 300, incrementSeconds: 0),
        ChessTimeControl(initialSeconds: 600, incrementSeconds: 0),
        ChessTimeControl(initialSeconds: 900, incrementSeconds: 10),
        ChessTimeControl(initialSeconds: 0, incrementSeconds: 0)
    ]

    public static let defaultRapid = ChessTimeControl(initialSeconds: 600, incrementSeconds: 0)
}

public struct FideCategoryStats: Codable, Hashable, Sendable {
    public var rating: Int
    public var gamesPlayed: Int
    public var wins: Int
    public var draws: Int
    public var losses: Int
    public var peakRating: Int

    public init(
        rating: Int = FideRatingCalculator.initialRating,
        gamesPlayed: Int = 0,
        wins: Int = 0,
        draws: Int = 0,
        losses: Int = 0,
        peakRating: Int = FideRatingCalculator.initialRating
    ) {
        self.rating = max(FideRatingCalculator.ratingFloor, rating)
        self.gamesPlayed = max(0, gamesPlayed)
        self.wins = max(0, wins)
        self.draws = max(0, draws)
        self.losses = max(0, losses)
        self.peakRating = max(self.rating, peakRating)
    }

    public var isProvisional: Bool { gamesPlayed < FideRatingCalculator.provisionalGameThreshold }
}

public struct FideRatingUpdate: Codable, Hashable, Sendable {
    public let oldRating: Int
    public let newRating: Int
    public let delta: Int
    public let kFactor: Int
    public let expectedScore: Double
    public let actualScore: Double
}

public enum FideRatingCalculator {
    public static let initialRating = 1400
    public static let ratingFloor = 1400
    public static let maxRatingDiff = 400
    public static let provisionalGameThreshold = 30
    public static let k40RatingCap = 2300
    public static let k10PeakThreshold = 2400

    public static func kFactor(rating: Int, gamesPlayed: Int, peakRating: Int) -> Int {
        let effectivePeak = max(rating, peakRating)
        if effectivePeak >= k10PeakThreshold {
            return 10
        }
        if gamesPlayed < provisionalGameThreshold && rating < k40RatingCap {
            return 40
        }
        return 20
    }

    public static func expectedScore(playerRating: Int, opponentRating: Int) -> Double {
        let rawDiff = Double(opponentRating) - Double(playerRating)
        let clampedDiff = min(Double(maxRatingDiff), max(-Double(maxRatingDiff), rawDiff))
        return 1.0 / (1.0 + pow(10.0, clampedDiff / 400.0))
    }

    public static func calculateUpdate(
        player: FideCategoryStats,
        opponentRating: Int,
        actualScore: Double
    ) -> FideRatingUpdate {
        let k = kFactor(
            rating: player.rating,
            gamesPlayed: player.gamesPlayed,
            peakRating: player.peakRating
        )
        let expected = expectedScore(playerRating: player.rating, opponentRating: opponentRating)
        let rawDelta = Int((Double(k) * (actualScore - expected)).rounded())
        let newRating = max(ratingFloor, player.rating + rawDelta)
        return FideRatingUpdate(
            oldRating: player.rating,
            newRating: newRating,
            delta: newRating - player.rating,
            kFactor: k,
            expectedScore: expected,
            actualScore: actualScore
        )
    }

    public static func applyingResult(
        to stats: FideCategoryStats,
        opponentRating: Int,
        actualScore: Double
    ) -> (FideCategoryStats, FideRatingUpdate) {
        let update = calculateUpdate(player: stats, opponentRating: opponentRating, actualScore: actualScore)
        var next = stats
        next.rating = update.newRating
        next.gamesPlayed += 1
        next.peakRating = max(next.peakRating, update.newRating)
        if actualScore >= 0.75 {
            next.wins += 1
        } else if actualScore <= 0.25 {
            next.losses += 1
        } else {
            next.draws += 1
        }
        return (next, update)
    }
}

public struct FideRatingProfile: Codable, Hashable, Sendable {
    public var statsByCategory: [ChessRatingCategory: FideCategoryStats]

    public init(statsByCategory: [ChessRatingCategory: FideCategoryStats] = [:]) {
        var populated = statsByCategory
        for cat in ChessRatingCategory.allCases where populated[cat] == nil {
            populated[cat] = FideCategoryStats()
        }
        self.statsByCategory = populated
    }

    public func stats(for category: ChessRatingCategory) -> FideCategoryStats {
        statsByCategory[category] ?? FideCategoryStats()
    }

    public mutating func recordResult(
        category: ChessRatingCategory,
        opponentRating: Int,
        actualScore: Double
    ) -> FideRatingUpdate {
        let current = stats(for: category)
        let (updated, delta) = FideRatingCalculator.applyingResult(
            to: current,
            opponentRating: opponentRating,
            actualScore: actualScore
        )
        statsByCategory[category] = updated
        return delta
    }
}

public final class FideRatingStore {
    private static let storageKey = "bitchat.chess.fide_rating_profile.v1"
    private let defaults: UserDefaults
    let usesStandardDefaults: Bool

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.usesStandardDefaults = defaults === UserDefaults.standard
    }

    public func load() -> FideRatingProfile {
        guard let data = defaults.data(forKey: Self.storageKey),
              let profile = try? JSONDecoder().decode(FideRatingProfile.self, from: data) else {
            return FideRatingProfile()
        }
        return profile
    }

    public func save(_ profile: FideRatingProfile) {
        if let data = try? JSONEncoder().encode(profile) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    public func clear() {
        defaults.removeObject(forKey: Self.storageKey)
        clearCorrectionJournal()
    }

    private static let correctionKey = "bitchat.chess.correction_journal.v1"

    func saveCorrectionJournal(_ journal: ChessCorrectionJournal) {
        if journal.isEmpty {
            clearCorrectionJournal()
            return
        }
        if let data = try? JSONEncoder().encode(journal) {
            defaults.set(data, forKey: Self.correctionKey)
        }
    }

    func clearCorrectionJournal() {
        defaults.removeObject(forKey: Self.correctionKey)
    }

    func loadCorrectionJournal() -> ChessCorrectionJournal? {
        guard let data = defaults.data(forKey: Self.correctionKey) else { return nil }
        return try? JSONDecoder().decode(ChessCorrectionJournal.self, from: data)
    }
}

struct ChessCorrectionJournal: Codable {
    var ratingBaseline: FideRatingProfile
    var ratingEvents: [ChessRatingEventRecord]
    var crossedResignOfferByGameID: [String: Int]
    var localDrawAcceptByGameID: [String: Int]
    var matches: [ChessMatchSession]

    var isEmpty: Bool {
        ratingEvents.isEmpty
            && crossedResignOfferByGameID.isEmpty
            && localDrawAcceptByGameID.isEmpty
            && matches.isEmpty
    }
}

struct ChessRatingEventRecord: Codable {
    var gameId: String
    var category: ChessRatingCategory
    var opponentRating: Int
    var score: Double
}
