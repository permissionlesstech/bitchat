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
import Observation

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

@Observable
@MainActor
final class LocalWebOfTrustService {
    static let shared = LocalWebOfTrustService()

    /// Monotonic counter bumped whenever blocked Nostr pubkeys change so SwiftUI
    /// feed views reading `blockedNostrPubkeys()` refresh automatically without
    /// per-view `NotificationCenter` subscriptions.
    private(set) var blockedNostrPubkeysRevision: UInt64 = 0

    @ObservationIgnored private var identityManager: SecureIdentityStateManagerProtocol?
    @ObservationIgnored private weak var nostrPeerRouteStore: NostrPeerRouteStore?
    @ObservationIgnored private let favoritesService: FavoritesPersistenceService
    @ObservationIgnored private let customNoiseKeyLookup: (@MainActor (_ nostrPubkeyHex: String) -> Data?)?
    @ObservationIgnored private let isVerifiedFingerprintOverride: ((_ fingerprint: String) -> Bool)?
    @ObservationIgnored private let validVoucherCountOverride: ((_ fingerprint: String) -> Int)?
    @ObservationIgnored private nonisolated let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var blockedUsersObserver: NSObjectProtocol?
    /// Memoized SHA-256 hex fingerprints for Noise keys so rendering feed cards
    /// does not re-hash the same 32-byte keys on every pass.
    @ObservationIgnored private var fingerprintByNoiseKey: [Data: String] = [:]

    init(
        identityManager: SecureIdentityStateManagerProtocol? = nil,
        nostrPeerRouteStore: NostrPeerRouteStore? = nil,
        favoritesService: FavoritesPersistenceService = .shared,
        notificationCenter: NotificationCenter = .default,
        noiseKeyLookup: (@MainActor (_ nostrPubkeyHex: String) -> Data?)? = nil,
        isVerifiedFingerprint: ((_ fingerprint: String) -> Bool)? = nil,
        validVoucherCount: ((_ fingerprint: String) -> Int)? = nil
    ) {
        self.identityManager = identityManager
        self.nostrPeerRouteStore = nostrPeerRouteStore
        self.favoritesService = favoritesService
        self.notificationCenter = notificationCenter
        self.customNoiseKeyLookup = noiseKeyLookup
        self.isVerifiedFingerprintOverride = isVerifiedFingerprint
        self.validVoucherCountOverride = validVoucherCount
        self.blockedUsersObserver = notificationCenter.addObserver(
            forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.blockedNostrPubkeysRevision &+= 1
            }
        }
    }

    deinit {
        if let blockedUsersObserver {
            notificationCenter.removeObserver(blockedUsersObserver)
        }
    }

    func configure(
        identityManager: SecureIdentityStateManagerProtocol,
        nostrPeerRouteStore: NostrPeerRouteStore? = nil
    ) {
        self.identityManager = identityManager
        if let nostrPeerRouteStore {
            self.nostrPeerRouteStore = nostrPeerRouteStore
        }
        blockedNostrPubkeysRevision &+= 1
    }

    func resetForPanic() {
        fingerprintByNoiseKey.removeAll(keepingCapacity: false)
        blockedNostrPubkeysRevision &+= 1
    }

    private func isSiblingNostrBlocked(
        forNoiseKey noiseKey: Data,
        blockedNostr: Set<String>
    ) -> Bool {
        guard !blockedNostr.isEmpty else { return false }
        if let favHex = favoritesService.nostrPubkeyHex(for: noiseKey),
           blockedNostr.contains(favHex) {
            return true
        }
        if let routeKey = nostrPeerRouteStore?.nostrPubkeyHex(forNoiseKey: noiseKey),
           blockedNostr.contains(routeKey) {
            return true
        }
        return false
    }

    private func isKeyOrSiblingBlocked(
        _ noiseKey: Data,
        blockedNostr: Set<String>,
        identityManager: SecureIdentityStateManagerProtocol
    ) -> Bool {
        identityManager.isBlocked(fingerprint: cachedFingerprint(forNoiseKey: noiseKey))
            || isSiblingNostrBlocked(forNoiseKey: noiseKey, blockedNostr: blockedNostr)
    }

    private func cachedFingerprint(forNoiseKey noiseKey: Data) -> String {
        if customNoiseKeyLookup == nil,
           let indexed = favoritesService.fingerprint(for: noiseKey)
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
            favoriteKeys = favoritesService.noisePublicKeys(forNostrPubkey: normalizedKey)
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
        let blockedNostr = blockedNostrPubkeys()
        if identityManager.isBlocked(fingerprint: primaryFingerprint) {
            return .none
        }
        if blockedNostr.contains(normalizedKey) {
            return .none
        }
        if customNoiseKeyLookup == nil {
            if isSiblingNostrBlocked(forNoiseKey: primaryNoiseKey, blockedNostr: blockedNostr) {
                return .none
            }
            if favoriteKeys.dropFirst().contains(where: {
                isKeyOrSiblingBlocked($0, blockedNostr: blockedNostr, identityManager: identityManager)
            }) {
                return .none
            }
            let extraRoutes = routeKeys ?? nostrPeerRouteStore?.noisePublicKeys(forNostrPubkey: normalizedKey) ?? []
            if extraRoutes.contains(where: {
                $0 != primaryNoiseKey && !favoriteKeys.contains($0)
                    && isKeyOrSiblingBlocked($0, blockedNostr: blockedNostr, identityManager: identityManager)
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
        _ = blockedNostrPubkeysRevision
        return identityManager?.getBlockedNostrPubkeys() ?? []
    }

    func blockNostrAuthor(_ nostrPubkeyHex: String) {
        guard let normalizedKey = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkeyHex) else { return }
        identityManager?.setNostrBlocked(normalizedKey, isBlocked: true)
        blockedNostrPubkeysRevision &+= 1
    }

    func unblockNostrAuthor(_ nostrPubkeyHex: String) {
        guard let normalizedKey = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkeyHex) else { return }
        identityManager?.setNostrBlocked(normalizedKey, isBlocked: false)
        blockedNostrPubkeysRevision &+= 1
    }
}
