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
    /// The same for `trust(forNostrPubkey:)`: bumped when a vouch arrives or a
    /// verification changes.
    private var trustRevision: UInt64 = 0

    @ObservationIgnored private var identityManager: SecureIdentityStateManagerProtocol?
    @ObservationIgnored private weak var nostrPeerRouteStore: NostrPeerRouteStore?
    @ObservationIgnored private let favoritesService: FavoritesPersistenceService
    @ObservationIgnored private let customNoiseKeyLookup: (@MainActor (_ nostrPubkeyHex: String) -> Data?)?
    @ObservationIgnored private let isVerifiedFingerprintOverride: ((_ fingerprint: String) -> Bool)?
    @ObservationIgnored private let validVoucherCountOverride: ((_ fingerprint: String) -> Int)?
    @ObservationIgnored private nonisolated let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var blockedUsersObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var peerStatusObserver: NSObjectProtocol?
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
        self.peerStatusObserver = notificationCenter.addObserver(
            forName: .peerStatusUpdated,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.trustRevision &+= 1
            }
        }
    }

    deinit {
        if let blockedUsersObserver {
            notificationCenter.removeObserver(blockedUsersObserver)
        }
        if let peerStatusObserver {
            notificationCenter.removeObserver(peerStatusObserver)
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
        trustRevision &+= 1
    }

    func resetForPanic() {
        fingerprintByNoiseKey.removeAll(keepingCapacity: false)
        blockedNostrPubkeysRevision &+= 1
        trustRevision &+= 1
    }

    private func resolveNoiseKey(forNostrPubkey nostrPubkeyHex: String) -> Data? {
        if let customNoiseKeyLookup {
            return customNoiseKeyLookup(nostrPubkeyHex)
        }
        return favoritesService.noisePublicKey(forNostrPubkey: nostrPubkeyHex)
            ?? nostrPeerRouteStore?.noisePublicKey(forNostrPubkey: nostrPubkeyHex)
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

    func trust(forNostrPubkey nostrPubkeyHex: String) -> FeedAuthorTrust {
        _ = trustRevision
        guard let noiseKey = resolveNoiseKey(forNostrPubkey: nostrPubkeyHex.lowercased()) else {
            return .none
        }
        let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
        let verified = isVerifiedFingerprintOverride?(fingerprint)
            ?? identityManager?.isVerified(fingerprint: fingerprint)
            ?? false
        if verified {
            return .verified
        }
        let vouchers = validVoucherCountOverride?(fingerprint)
            ?? identityManager?.validVouchers(for: fingerprint).count
            ?? 0
        if vouchers > 0 {
            return .vouched(voucherCount: vouchers)
        }
        return .none
    }

    func isTrustedAuthor(_ nostrPubkeyHex: String) -> Bool {
        trust(forNostrPubkey: nostrPubkeyHex).isTrusted
    }

    func blockedNostrPubkeys() -> Set<String> {
        _ = blockedNostrPubkeysRevision
        return identityManager?.getBlockedNostrPubkeys() ?? []
    }

    func blockNostrAuthor(_ nostrPubkeyHex: String) {
        identityManager?.setNostrBlocked(nostrPubkeyHex, isBlocked: true)
        blockedNostrPubkeysRevision &+= 1
    }

    func unblockNostrAuthor(_ nostrPubkeyHex: String) {
        identityManager?.setNostrBlocked(nostrPubkeyHex, isBlocked: false)
        blockedNostrPubkeysRevision &+= 1
    }
}
