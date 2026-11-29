//
// MockIdentityManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import BitFoundation
@testable import bitchat

final class MockIdentityManager: SecureIdentityStateManagerProtocol {
    private var blockedFingerprints: Set<String> = []
    private var blockedNostrPubkeys: Set<String> = []
    private var blockedNostrByFingerprint: [String: String] = [:]
    private var socialIdentities: [String: SocialIdentity] = [:]
    private var privateMediaCapableFingerprints: Set<String> = []
    private var authenticatedSigningKeys: [String: Data] = [:]

    init(_: KeychainManagerProtocol) {}
    
    func forceSave() {}
    
    func getSocialIdentity(for fingerprint: String) -> SocialIdentity? {
        socialIdentities[fingerprint]
    }
    
    func upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String?) {}
    
    func getCryptoIdentitiesByPeerIDPrefix(_ peerID: PeerID) -> [CryptographicIdentity] {
        []
    }
    
    func updateSocialIdentity(_ identity: SocialIdentity) {
        socialIdentities[identity.fingerprint] = identity
        if identity.isBlocked {
            blockedFingerprints.insert(identity.fingerprint)
        } else {
            blockedFingerprints.remove(identity.fingerprint)
        }
    }
    
    func isBlocked(fingerprint: String) -> Bool {
        blockedFingerprints.contains(fingerprint) || socialIdentities[fingerprint]?.isBlocked == true
    }
    
    func setBlocked(_ fingerprint: String, isBlocked: Bool) {
        if var identity = socialIdentities[fingerprint] {
            identity.isBlocked = isBlocked
            socialIdentities[fingerprint] = identity
        } else {
            let identity = SocialIdentity(
                fingerprint: fingerprint,
                localPetname: nil,
                claimedNickname: "",
                trustLevel: .unknown,
                isFavorite: false,
                isBlocked: isBlocked,
                notes: nil
            )
            socialIdentities[fingerprint] = identity
        }
        if isBlocked {
            blockedFingerprints.insert(fingerprint)
        } else {
            blockedFingerprints.remove(fingerprint)
            if let associated = blockedNostrByFingerprint.removeValue(forKey: fingerprint),
               !blockedNostrByFingerprint.values.contains(associated) {
                blockedNostrPubkeys.remove(associated)
            }
        }
    }

    private var nearbyNotificationMutedFingerprints: Set<String> = []

    func isNearbyNotificationMuted(fingerprint: String) -> Bool {
        nearbyNotificationMutedFingerprints.contains(fingerprint)
    }

    func suppressesNearbyNotification(fingerprint: String) -> Bool {
        isBlocked(fingerprint: fingerprint) || isNearbyNotificationMuted(fingerprint: fingerprint)
    }

    func setNearbyNotificationMuted(_ fingerprint: String, muted: Bool) {
        if muted {
            nearbyNotificationMutedFingerprints.insert(fingerprint)
        } else {
            nearbyNotificationMutedFingerprints.remove(fingerprint)
        }
    }
    
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeys.contains(pubkeyHexLowercased.lowercased())
    }
    
    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        let key = pubkeyHexLowercased.lowercased()
        if isBlocked {
            blockedNostrPubkeys.insert(key)
        } else {
            blockedNostrPubkeys.remove(key)
            blockedNostrByFingerprint = blockedNostrByFingerprint.filter { $0.value != key }
        }
    }

    func setAssociatedNostrBlock(forFingerprint fingerprint: String, nostrPubkeyHex: String) {
        let key = nostrPubkeyHex.lowercased()
        blockedNostrPubkeys.insert(key)
        blockedNostrByFingerprint[fingerprint] = key
    }
    
    func getBlockedNostrPubkeys() -> Set<String> {
        blockedNostrPubkeys
    }
    
    func clearAllIdentityData() {
        privateMediaCapableFingerprints.removeAll()
        authenticatedSigningKeys.removeAll()
    }
    
    func setVerified(fingerprint: String, verified: Bool) {}

    func isVerified(fingerprint: String) -> Bool {
        true
    }

    func getVerifiedFingerprints() -> Set<String> {
        Set()
    }

    func markPrivateMediaCapable(fingerprint: String) {
        privateMediaCapableFingerprints.insert(fingerprint)
    }

    func hasObservedPrivateMediaCapability(fingerprint: String) -> Bool {
        privateMediaCapableFingerprints.contains(fingerprint)
    }

    func bindAuthenticatedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        authenticatedSigningKeys[fingerprint] = signingPublicKey
    }

    func authenticatedSigningPublicKey(forFingerprint fingerprint: String) -> Data? {
        authenticatedSigningKeys[fingerprint]
    }

    // MARK: Vouching (transitive verification)

    private var vouchesByVouchee: [String: [VouchRecord]] = [:]
    private var vouchBatchSentAt: [String: Date] = [:]

    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool {
        guard voucheeFingerprint != voucherFingerprint else { return false }
        var records = vouchesByVouchee[voucheeFingerprint] ?? []
        records.removeAll { $0.voucherFingerprint == voucherFingerprint }
        records.append(VouchRecord(voucherFingerprint: voucherFingerprint, timestamp: timestamp))
        vouchesByVouchee[voucheeFingerprint] = records
        return true
    }

    func validVouchers(for fingerprint: String) -> [VouchRecord] {
        vouchesByVouchee[fingerprint] ?? []
    }

    func isVouched(fingerprint: String) -> Bool {
        !(vouchesByVouchee[fingerprint] ?? []).isEmpty
    }

    func lastVouchBatchSent(to fingerprint: String) -> Date? {
        vouchBatchSentAt[fingerprint]
    }

    func markVouchBatchSent(to fingerprint: String, at date: Date) {
        vouchBatchSentAt[fingerprint] = date
    }

    func signingPublicKey(forFingerprint fingerprint: String) -> Data? {
        nil
    }

    func mostRecentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String] {
        []
    }
}
