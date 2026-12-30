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

final class MockIdentityManager: SecureIdentityStateManagerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var blockedFingerprints: Set<String> = []
    private var blockedNostrPubkeys: Set<String> = []
    private var blockedNostrByFingerprint: [String: Set<String>] = [:]
    private var socialIdentities: [String: SocialIdentity] = [:]
    private var privateMediaCapableFingerprints: Set<String> = []
    private var authenticatedSigningKeys: [String: Data] = [:]
    private var vouchedSigningKeys: [String: Data] = [:]

    init(_: KeychainManagerProtocol) {}
    
    func forceSave() {}
    
    func getSocialIdentity(for fingerprint: String) -> SocialIdentity? {
        lock.withLock { socialIdentities[fingerprint] }
    }

    func getBlockedSocialIdentities() -> [SocialIdentity] {
        lock.withLock {
            socialIdentities.values.filter { $0.isBlocked || blockedFingerprints.contains($0.fingerprint) }
        }
    }
    
    func upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String?) {}

    func recordInviteSigningKey(_ signingPublicKey: Data, fingerprint: String, noisePublicKey: Data, claimedNickname: String) {}
    
    func getCryptoIdentitiesByPeerIDPrefix(_ peerID: PeerID) -> [CryptographicIdentity] {
        []
    }
    
    func updateSocialIdentity(_ identity: SocialIdentity) {
        lock.withLock {
            socialIdentities[identity.fingerprint] = identity
            if identity.isBlocked {
                blockedFingerprints.insert(identity.fingerprint)
            } else {
                blockedFingerprints.remove(identity.fingerprint)
            }
        }
    }
    
    func isBlocked(fingerprint: String) -> Bool {
        lock.withLock {
            blockedFingerprints.contains(fingerprint) || socialIdentities[fingerprint]?.isBlocked == true
        }
    }
    
    func setBlocked(_ fingerprint: String, isBlocked: Bool) {
        lock.withLock {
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
                if let associated = blockedNostrByFingerprint.removeValue(forKey: fingerprint) {
                    for hex in associated where !blockedNostrByFingerprint.values.contains(where: { $0.contains(hex) }) {
                        blockedNostrPubkeys.remove(hex)
                    }
                }
            }
        }
    }
    
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        lock.withLock {
            blockedNostrPubkeys.contains(pubkeyHexLowercased.lowercased())
        }
    }
    
    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        let key = pubkeyHexLowercased.lowercased()
        lock.withLock {
            if isBlocked {
                blockedNostrPubkeys.insert(key)
            } else {
                blockedNostrPubkeys.remove(key)
                for (fp, var keys) in blockedNostrByFingerprint where keys.remove(key) != nil {
                    if keys.isEmpty {
                        blockedNostrByFingerprint.removeValue(forKey: fp)
                    } else {
                        blockedNostrByFingerprint[fp] = keys
                    }
                }
            }
        }
    }

    func setAssociatedNostrBlock(forFingerprint fingerprint: String, nostrPubkeyHex: String) {
        let key = nostrPubkeyHex.lowercased()
        lock.withLock {
            blockedNostrPubkeys.insert(key)
            blockedNostrByFingerprint[fingerprint, default: []].insert(key)
        }
    }
    
    func getBlockedNostrPubkeys() -> Set<String> {
        lock.withLock { blockedNostrPubkeys }
    }
    
    func clearAllIdentityData() {
        lock.withLock {
            privateMediaCapableFingerprints.removeAll()
            authenticatedSigningKeys.removeAll()
            vouchedSigningKeys.removeAll()
        }
    }
    
    func setVerified(fingerprint: String, verified: Bool) {}

    func isVerified(fingerprint: String) -> Bool {
        true
    }

    func getVerifiedFingerprints() -> Set<String> {
        Set()
    }

    func markPrivateMediaCapable(fingerprint: String) {
        _ = lock.withLock { privateMediaCapableFingerprints.insert(fingerprint) }
    }

    func hasObservedPrivateMediaCapability(fingerprint: String) -> Bool {
        lock.withLock { privateMediaCapableFingerprints.contains(fingerprint) }
    }

    func bindAuthenticatedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        lock.withLock {
            authenticatedSigningKeys[fingerprint] = signingPublicKey
            vouchedSigningKeys[fingerprint] = nil
        }
    }

    func bindVouchedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        lock.withLock {
            if authenticatedSigningKeys[fingerprint] == nil, vouchedSigningKeys[fingerprint] == nil {
                vouchedSigningKeys[fingerprint] = signingPublicKey
            }
        }
    }

    func authenticatedSigningPublicKey(forFingerprint fingerprint: String) -> Data? {
        lock.withLock { authenticatedSigningKeys[fingerprint] ?? vouchedSigningKeys[fingerprint] }
    }

    func sessionBoundSigningPublicKey(forFingerprint fingerprint: String) -> Data? {
        lock.withLock { authenticatedSigningKeys[fingerprint] }
    }

    // MARK: Vouching (transitive verification)

    private var vouchesByVouchee: [String: [VouchRecord]] = [:]
    private var vouchBatchSentAt: [String: Date] = [:]

    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool {
        guard voucheeFingerprint != voucherFingerprint else { return false }
        return lock.withLock {
            var records = vouchesByVouchee[voucheeFingerprint] ?? []
            records.removeAll { $0.voucherFingerprint == voucherFingerprint }
            records.append(VouchRecord(voucherFingerprint: voucherFingerprint, timestamp: timestamp))
            vouchesByVouchee[voucheeFingerprint] = records
            return true
        }
    }

    func validVouchers(for fingerprint: String) -> [VouchRecord] {
        lock.withLock { vouchesByVouchee[fingerprint] ?? [] }
    }

    func isVouched(fingerprint: String) -> Bool {
        lock.withLock { !(vouchesByVouchee[fingerprint] ?? []).isEmpty }
    }

    func lastVouchBatchSent(to fingerprint: String) -> Date? {
        lock.withLock { vouchBatchSentAt[fingerprint] }
    }

    func markVouchBatchSent(to fingerprint: String, at date: Date) {
        lock.withLock { vouchBatchSentAt[fingerprint] = date }
    }

    func signingPublicKey(forFingerprint fingerprint: String) -> Data? {
        nil
    }

    func mostRecentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String] {
        []
    }
}
