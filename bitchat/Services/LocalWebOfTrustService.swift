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
    }

    private func isSiblingNostrBlocked(
        forNoiseKey noiseKey: Data,
        excluding normalizedKey: String,
        blockedNostr: Set<String>
    ) -> Bool {
        guard !blockedNostr.isEmpty else { return false }
        if let favHex = resolvedFavoritesService.nostrPubkeyHex(for: noiseKey),
           favHex != normalizedKey,
           blockedNostr.contains(favHex) {
            return true
        }
        if let routeKey = nostrPeerRouteStore?.nostrPubkeyHex(forNoiseKey: noiseKey),
           routeKey != normalizedKey,
           blockedNostr.contains(routeKey) {
            return true
        }
        return false
    }

    private func isKeyOrSiblingBlocked(
        _ noiseKey: Data,
        excluding normalizedKey: String,
        blockedNostr: Set<String>,
        identityManager: SecureIdentityStateManagerProtocol
    ) -> Bool {
        identityManager.isBlocked(fingerprint: cachedFingerprint(forNoiseKey: noiseKey))
            || isSiblingNostrBlocked(forNoiseKey: noiseKey, excluding: normalizedKey, blockedNostr: blockedNostr)
    }

    private func cachedFingerprint(forNoiseKey noiseKey: Data) -> String {
        if customNoiseKeyLookup == nil,
           let indexed = resolvedFavoritesService.fingerprint(for: noiseKey)
            ?? nostrPeerRouteStore?.fingerprint(forNoiseKey: noiseKey) {
            return indexed
        }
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

    func trust(forNostrPubkey nostrPubkeyHex: String) -> FeedAuthorTrust {
        guard let normalizedKey = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkeyHex) else {
            return .none
        }
        var favoriteKeys: [Data] = []
        var routeKeys: [Data]?
        let primaryNoiseKey: Data?
        if let customNoiseKeyLookup {
            primaryNoiseKey = customNoiseKeyLookup(normalizedKey)
        } else {
            favoriteKeys = resolvedFavoritesService.noisePublicKeys(forNostrPubkey: normalizedKey)
            if let primaryFavoriteKey = favoriteKeys.first {
                primaryNoiseKey = primaryFavoriteKey
            } else {
                let resolved = nostrPeerRouteStore?.noisePublicKeys(forNostrPubkey: normalizedKey) ?? []
                routeKeys = resolved
                primaryNoiseKey = resolved.first
            }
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
            if isSiblingNostrBlocked(forNoiseKey: primaryNoiseKey, excluding: normalizedKey, blockedNostr: blockedNostr) {
                return .none
            }
            if favoriteKeys.dropFirst().contains(where: {
                isKeyOrSiblingBlocked($0, excluding: normalizedKey, blockedNostr: blockedNostr, identityManager: identityManager)
            }) {
                return .none
            }
            let extraRoutes = routeKeys ?? nostrPeerRouteStore?.noisePublicKeys(forNostrPubkey: normalizedKey) ?? []
            if extraRoutes.contains(where: {
                $0 != primaryNoiseKey && !favoriteKeys.contains($0)
                    && isKeyOrSiblingBlocked($0, excluding: normalizedKey, blockedNostr: blockedNostr, identityManager: identityManager)
            }) {
                return .none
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
        guard let normalizedKey = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkeyHex) else { return }
        identityManager?.setNostrBlocked(normalizedKey, isBlocked: true)
    }

    func unblockNostrAuthor(_ nostrPubkeyHex: String) {
        guard let normalizedKey = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkeyHex) else { return }
        identityManager?.setNostrBlocked(normalizedKey, isBlocked: false)
    }
}
