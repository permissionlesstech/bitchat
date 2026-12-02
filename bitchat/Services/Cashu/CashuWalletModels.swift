import Foundation

enum StoredProofStatus: String, Codable, Equatable, Sendable {
    /// Confirmed unspent proof owned exclusively by this wallet (freshly swapped or minted).
    case unspent
    /// Received offline; bearer proof saved locally and awaiting online NUT-03 swap to lock ownership.
    case pendingClaim
    /// Sent as a bearer token; can be reclaimed via NUT-07 + NUT-03 if recipient hasn't redeemed it.
    case pendingSend
    /// Confirmed spent or swapped away.
    case spent
}

struct StoredCashuProof: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(mintURL)|\(proof.id)|\(proof.secret)" }
    let mintURL: String
    let unit: String
    let proof: CashuProof
    var status: StoredProofStatus
    var dleqVerifiedOffline: Bool
    let addedAt: Date
    var sentTokenID: String?
    var claimTransactionID: String? = nil
}

struct CashuWalletTransaction: Codable, Equatable, Identifiable, Sendable {
    enum Direction: String, Codable, Equatable, Sendable {
        case received
        case sent
        case reclaimed
    }

    enum State: String, Codable, Equatable, Sendable {
        case confirmed
        case pendingOffline
        case pendingRecipient
        case failed
    }

    let id: String
    let direction: Direction
    let amount: Int
    let unit: String
    let mintURL: String
    let memo: String?
    let peerNickname: String?
    let tokenString: String?
    let timestamp: Date
    var state: State

    var mintHost: String {
        URL(string: mintURL)?.host?.lowercased() ?? mintURL
    }
}

enum CashuClaimOutcome: Equatable, Sendable {
    case claimedOnline(amount: Int, unit: String, mintHost: String)
    case savedOfflinePendingSwap(amount: Int, unit: String, mintHost: String, dleqVerified: Bool)
    case alreadyClaimed
}

enum CashuWalletError: Error, Equatable, LocalizedError {
    case invalidToken
    case insufficientBalance(available: Int, requested: Int)
    case exactOfflineChangeUnavailable(availableOfflineAmounts: [Int])
    case tokenExceedsMessageLimit(bytes: Int, limit: Int)
    case storageUnavailable
    case mintSwapFailed(String)
    case transactionNotReclaimable

    var errorDescription: String? {
        switch self {
        case .invalidToken:
            return "That doesn't look like a valid Cashu token."
        case .insufficientBalance(let available, let requested):
            return "Insufficient balance (\(available) available, \(requested) requested)."
        case .exactOfflineChangeUnavailable(let amounts):
            let sample = amounts.prefix(5).map(String.init).joined(separator: ", ")
            return "Offline exact change unavailable. Connect to split, or send an exact amount (\(sample))."
        case .tokenExceedsMessageLimit(let bytes, let limit):
            return "Token is too large for private chat (\(bytes)B / \(limit)B limit). Create & copy it from Pocket Wallet instead."
        case .storageUnavailable:
            return "Wallet storage is temporarily locked."
        case .mintSwapFailed(let reason):
            return "Mint swap failed: \(reason)"
        case .transactionNotReclaimable:
            return "This transfer cannot be reclaimed."
        }
    }
}

