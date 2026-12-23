import Foundation

enum StoredProofStatus: String, Codable, Equatable, Sendable {
    /// Confirmed unspent proof owned exclusively by this wallet (freshly swapped or minted).
    case unspent
    /// Received offline; bearer proof saved locally and awaiting online NUT-03 swap to lock ownership.
    /// Nothing has confirmed its value yet: the mint may never have issued it, or may have
    /// seen it spent already. It is never shown or counted as claimed.
    case pendingClaim
    /// Sent as a bearer token; can be reclaimed via NUT-07 + NUT-03 if recipient hasn't redeemed it.
    case pendingSend
    /// Confirmed spent or swapped away.
    case spent
}

struct StoredCashuProof: Codable, Equatable, Identifiable, Sendable {
    static func makeID(mintURL: String, keysetID: String, secret: String) -> String {
        makeID(canonicalMintURL: CashuProtocol.canonicalMintURL(mintURL), keysetID: keysetID, secret: secret)
    }

    static func makeID(canonicalMintURL: String, keysetID: String, secret: String) -> String {
        "\(canonicalMintURL)|\(keysetID)|\(secret)"
    }

    /// Cached in-memory canonical proof ID (omitted from `CodingKeys` so JSON
    /// persistence stays secret-minimal and backwards-compatible).
    let id: String
    let mintURL: String
    let unit: String
    let proof: CashuProof
    var status: StoredProofStatus
    var dleqVerifiedOffline: Bool
    let addedAt: Date
    var sentTokenID: String?
    var claimTransactionID: String?

    init(
        mintURL: String,
        unit: String,
        proof: CashuProof,
        status: StoredProofStatus,
        dleqVerifiedOffline: Bool,
        addedAt: Date,
        sentTokenID: String?,
        claimTransactionID: String? = nil
    ) {
        let canonical = CashuProtocol.canonicalMintURL(mintURL)
        self.mintURL = canonical
        self.id = Self.makeID(canonicalMintURL: canonical, keysetID: proof.id, secret: proof.secret)
        self.unit = unit
        self.proof = proof
        self.status = status
        self.dleqVerifiedOffline = dleqVerifiedOffline
        self.addedAt = addedAt
        self.sentTokenID = sentTokenID
        self.claimTransactionID = claimTransactionID
    }

    private enum CodingKeys: String, CodingKey {
        case mintURL, unit, proof, status, dleqVerifiedOffline, addedAt, sentTokenID, claimTransactionID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawMintURL = try c.decode(String.self, forKey: .mintURL)
        let canonical = CashuProtocol.canonicalMintURL(rawMintURL)
        mintURL = canonical
        unit = try c.decode(String.self, forKey: .unit)
        proof = try c.decode(CashuProof.self, forKey: .proof)
        id = Self.makeID(canonicalMintURL: canonical, keysetID: proof.id, secret: proof.secret)
        status = try c.decode(StoredProofStatus.self, forKey: .status)
        dleqVerifiedOffline = try c.decode(Bool.self, forKey: .dleqVerifiedOffline)
        addedAt = try c.decode(Date.self, forKey: .addedAt)
        sentTokenID = try c.decodeIfPresent(String.self, forKey: .sentTokenID)
        claimTransactionID = try c.decodeIfPresent(String.self, forKey: .claimTransactionID)
    }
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
    var settledClaimAmount: Int?

    /// A send the recipient has not claimed yet, so its proofs can still be reclaimed.
    var isReclaimablePendingSend: Bool { direction == .sent && state == .pendingRecipient }

    init(
        id: String,
        direction: Direction,
        amount: Int,
        unit: String,
        mintURL: String,
        memo: String?,
        peerNickname: String?,
        tokenString: String?,
        timestamp: Date,
        state: State,
        settledClaimAmount: Int? = nil
    ) {
        self.id = id
        self.direction = direction
        self.amount = amount
        self.unit = unit
        self.mintURL = CashuProtocol.canonicalMintURL(mintURL)
        self.memo = memo
        self.peerNickname = peerNickname
        self.tokenString = tokenString
        self.timestamp = timestamp
        self.state = state
        self.settledClaimAmount = settledClaimAmount
    }

    private enum CodingKeys: String, CodingKey {
        case id, direction, amount, unit, mintURL, memo, peerNickname, tokenString, timestamp, state
        case settledClaimAmount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        direction = try c.decode(Direction.self, forKey: .direction)
        amount = try c.decode(Int.self, forKey: .amount)
        unit = try c.decode(String.self, forKey: .unit)
        let rawMintURL = try c.decode(String.self, forKey: .mintURL)
        mintURL = CashuProtocol.canonicalMintURL(rawMintURL)
        memo = try c.decodeIfPresent(String.self, forKey: .memo)
        peerNickname = try c.decodeIfPresent(String.self, forKey: .peerNickname)
        tokenString = try c.decodeIfPresent(String.self, forKey: .tokenString)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        state = try c.decode(State.self, forKey: .state)
        settledClaimAmount = try c.decodeIfPresent(Int.self, forKey: .settledClaimAmount)
    }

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
    case untrustedMint(String)
    case conditionalTokenNeedsMint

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
        case .untrustedMint(let mintURL):
            return "Untrusted mint (\(mintURL)). Confirm before contacting this mint."
        case .conditionalTokenNeedsMint:
            return "This token is locked to a spending condition. It can only be claimed while its mint is reachable."
        }
    }
}
