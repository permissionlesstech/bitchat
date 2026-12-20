//
// LocalWebOfTrustService.swift
// bitchat
//
// Bridges bitchat's physical in-person verification & transitive VouchAttestation
// graph (SecureIdentityStateManager + FavoritesPersistenceService) onto Nostr
// feed authors so users can filter feeds by real-world physical trust.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

/// Physical Web-of-Trust status for a Nostr feed author, derived strictly from
/// local in-person QR/Noise verification and signed VouchAttestations.
enum FeedAuthorTrust: Equatable, Sendable {
    /// Directly verified in person via Noise/QR fingerprint.
    case verified
    /// Transitively vouched for via signed VouchAttestation by ≥1 peer we verified.
    case vouched(voucherCount: Int)
    /// Not linked to a locally verified or vouched mesh identity.
    case none

    var isTrusted: Bool {
        switch self {
        case .verified, .vouched:
            return true
        case .none:
            return false
        }
    }
}

@MainActor
final class LocalWebOfTrustService {
    static let shared = LocalWebOfTrustService()

    private var identityManager: SecureIdentityStateManagerProtocol?
    private let injectedFavoritesService: FavoritesPersistenceService?
    private weak var nostrPeerRouteStore: NostrPeerRouteStore?
    private let customNoiseKeyLookup: (@MainActor (_ nostrPubkeyHex: String) -> Data?)?
    private let isVerifiedFingerprintOverride: ((_ fingerprint: String) -> Bool)?
    private let validVoucherCountOverride: ((_ fingerprint: String) -> Int)?
    /// Memoized SHA-256 hex fingerprints for Noise keys so rendering feed cards
    /// does not re-hash the same 32-byte keys on every pass.
    private var fingerprintByNoiseKey: [Data: String] = [:]
    /// Memoized normalized hex keys for valid non-canonical inputs (`npub1` or
    /// uppercase/whitespace-padded hex) so repeated renders skip Bech32 decoding.
    private var normalizedPubkeyByRaw: [String: String] = [:]

    private var resolvedFavoritesService: FavoritesPersistenceService {
        injectedFavoritesService ?? .shared
    }

    init(
        identityManager: SecureIdentityStateManagerProtocol? = nil,
        favoritesService: FavoritesPersistenceService? = nil,
        nostrPeerRouteStore: NostrPeerRouteStore? = nil,
        noiseKeyLookup: (@MainActor (_ nostrPubkeyHex: String) -> Data?)? = nil,
        isVerifiedFingerprint: ((_ fingerprint: String) -> Bool)? = nil,
        validVoucherCount: ((_ fingerprint: String) -> Int)? = nil
    ) {
        self.identityManager = identityManager
        self.injectedFavoritesService = favoritesService
        self.nostrPeerRouteStore = nostrPeerRouteStore
        self.customNoiseKeyLookup = noiseKeyLookup
        self.isVerifiedFingerprintOverride = isVerifiedFingerprint
        self.validVoucherCountOverride = validVoucherCount
    }

    func configure(
        identityManager: SecureIdentityStateManagerProtocol,
        nostrPeerRouteStore: NostrPeerRouteStore? = nil
    ) {
        self.identityManager = identityManager
        if let nostrPeerRouteStore {
            self.nostrPeerRouteStore = nostrPeerRouteStore
        }
    }

    func resetForPanic() {
        fingerprintByNoiseKey.removeAll(keepingCapacity: false)
        normalizedPubkeyByRaw.removeAll(keepingCapacity: false)
    }

    private func secondaryNoiseKeys(
        forNostrPubkey nostrPubkeyHex: String,
        excluding primaryNoiseKey: Data,
        hasFavoriteMatch: Bool
    ) -> [Data] {
        var keys: [Data] = []
        if hasFavoriteMatch {
            for (noiseKey, relationship) in resolvedFavoritesService.favorites where noiseKey != primaryNoiseKey {
                if let raw = relationship.peerNostrPublicKey,
                   normalizedPubkeyKey(raw) == nostrPubkeyHex {
                    keys.append(noiseKey)
                }
            }
        }
        if let routeStore = nostrPeerRouteStore,
           let routeKey = routeStore.noisePublicKey(forNostrPubkey: nostrPubkeyHex) {
            if routeKey != primaryNoiseKey, !keys.contains(routeKey) {
                keys.append(routeKey)
            }
            for (noiseKey, route) in routeStore.routes where noiseKey != routeKey && noiseKey != primaryNoiseKey {
                if normalizedPubkeyKey(route.nostrPubkeyHex) == nostrPubkeyHex,
                   !keys.contains(noiseKey) {
                    keys.append(noiseKey)
                }
            }
        }
        return keys
    }

    private func isSiblingNostrBlocked(
        forNoiseKey noiseKey: Data,
        excluding normalizedKey: String,
        blockedNostr: Set<String>
    ) -> Bool {
        guard !blockedNostr.isEmpty else { return false }
        let favHex = resolvedFavoritesService
            .getFavoriteStatus(for: noiseKey)?
            .peerNostrPublicKey
            .map(normalizedPubkeyKey)
            .flatMap { $0.isEmpty ? nil : $0 }
        if let favHex, favHex != normalizedKey, blockedNostr.contains(favHex) {
            return true
        }
        let routeHex = nostrPeerRouteStore?
            .nostrPubkeyHex(forNoiseKey: noiseKey)
            .map(normalizedPubkeyKey)
            .flatMap { $0.isEmpty ? nil : $0 }
        return routeHex.map {
            $0 != normalizedKey && blockedNostr.contains($0)
        } ?? false
    }

    private func cachedFingerprint(forNoiseKey noiseKey: Data) -> String {
        if let cached = fingerprintByNoiseKey[noiseKey] {
            return cached
        }
        let fp = noiseKey.sha256Fingerprint()
        if fingerprintByNoiseKey.count >= 512 {
            fingerprintByNoiseKey.removeAll(keepingCapacity: true)
        }
        fingerprintByNoiseKey[noiseKey] = fp
        return fp
    }

    private static func isCanonicalHex64(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        return value.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    private func normalizedPubkeyKey(_ raw: String) -> String {
        if Self.isCanonicalHex64(raw) {
            return raw
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }
        if Self.isCanonicalHex64(trimmed) {
            return trimmed
        }
        if let cached = normalizedPubkeyByRaw[trimmed] {
            return cached
        }
        if let hex = FavoritesPersistenceService.nostrPubkeyHex(from: trimmed) {
            if normalizedPubkeyByRaw.count >= 512 {
                normalizedPubkeyByRaw.removeAll(keepingCapacity: true)
            }
            normalizedPubkeyByRaw[trimmed] = hex
            return hex
        }
        return trimmed.lowercased()
    }

    func trust(forNostrPubkey nostrPubkeyHex: String) -> FeedAuthorTrust {
        let normalizedKey = normalizedPubkeyKey(nostrPubkeyHex)
        guard !normalizedKey.isEmpty else {
            return .none
        }
        let primaryNoiseKey: Data?
        let hasFavoriteMatch: Bool
        if let customNoiseKeyLookup {
            primaryNoiseKey = customNoiseKeyLookup(normalizedKey)
            hasFavoriteMatch = false
        } else if let favoriteKey = resolvedFavoritesService.noisePublicKey(forNostrPubkey: normalizedKey) {
            primaryNoiseKey = favoriteKey
            hasFavoriteMatch = true
        } else {
            primaryNoiseKey = nostrPeerRouteStore?.noisePublicKey(forNostrPubkey: normalizedKey)
            hasFavoriteMatch = false
        }
        guard let primaryNoiseKey else {
            return .none
        }
        let primaryFingerprint = cachedFingerprint(forNoiseKey: primaryNoiseKey)
        let verified = isVerifiedFingerprintOverride?(primaryFingerprint)
            ?? identityManager?.isVerified(fingerprint: primaryFingerprint)
            ?? false
        let resolvedTrust: FeedAuthorTrust
        if verified {
            resolvedTrust = .verified
        } else {
            let vouchers = validVoucherCountOverride?(primaryFingerprint)
                ?? identityManager?.validVouchers(for: primaryFingerprint).count
                ?? 0
            guard vouchers > 0 else {
                return .none
            }
            resolvedTrust = .vouched(voucherCount: vouchers)
        }
        guard let identityManager else {
            return resolvedTrust
        }
        if identityManager.isBlocked(fingerprint: primaryFingerprint) {
            return .none
        }
        let blockedNostr = identityManager.getBlockedNostrPubkeys()
        if blockedNostr.contains(normalizedKey) {
            return .none
        }
        if customNoiseKeyLookup == nil {
            if isSiblingNostrBlocked(
                forNoiseKey: primaryNoiseKey,
                excluding: normalizedKey,
                blockedNostr: blockedNostr
            ) {
                return .none
            }
            for secondaryKey in secondaryNoiseKeys(
                forNostrPubkey: normalizedKey,
                excluding: primaryNoiseKey,
                hasFavoriteMatch: hasFavoriteMatch
            ) {
                if identityManager.isBlocked(fingerprint: cachedFingerprint(forNoiseKey: secondaryKey)) {
                    return .none
                }
                if isSiblingNostrBlocked(
                    forNoiseKey: secondaryKey,
                    excluding: normalizedKey,
                    blockedNostr: blockedNostr
                ) {
                    return .none
                }
            }
        }
        return resolvedTrust
    }

    func isTrustedAuthor(_ nostrPubkeyHex: String) -> Bool {
        trust(forNostrPubkey: nostrPubkeyHex).isTrusted
    }

    func blockedNostrPubkeys() -> Set<String> {
        identityManager?.getBlockedNostrPubkeys() ?? []
    }

    func blockNostrAuthor(_ nostrPubkeyHex: String) {
        let normalizedKey = normalizedPubkeyKey(nostrPubkeyHex)
        guard !normalizedKey.isEmpty else { return }
        identityManager?.setNostrBlocked(normalizedKey, isBlocked: true)
    }

    func unblockNostrAuthor(_ nostrPubkeyHex: String) {
        let normalizedKey = normalizedPubkeyKey(nostrPubkeyHex)
        guard !normalizedKey.isEmpty else { return }
        identityManager?.setNostrBlocked(normalizedKey, isBlocked: false)
    }
}
