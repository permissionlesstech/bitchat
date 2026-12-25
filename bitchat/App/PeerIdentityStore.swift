import BitFoundation
import Foundation
import Observation

@Observable
@MainActor
final class PeerIdentityStore {
    private(set) var encryptionStatuses: [PeerID: EncryptionStatus] = [:]
    private(set) var verifiedFingerprints: Set<String> = []
    /// Monotonic counter bumped only when `verifiedFingerprints` changes so
    /// row renderers can track verification updates without copying the set.
    private(set) var verifiedFingerprintsRevision: UInt64 = 0

    @ObservationIgnored private(set) var peerFingerprintsByPeerID: [PeerID: String] = [:]
    @ObservationIgnored private(set) var selectedPrivateChatFingerprint: String?

    @ObservationIgnored private var stablePeerIDsByShortID: [PeerID: PeerID] = [:]
    @ObservationIgnored private var shortPeerIDsByStableID: [PeerID: PeerID] = [:]
    @ObservationIgnored private(set) var stablePeerMappingRevision: UInt64 = 0
    @ObservationIgnored private var encryptionStatusCache: [PeerID: EncryptionStatus] = [:]

    func stablePeerID(forShortID peerID: PeerID) -> PeerID? {
        stablePeerIDsByShortID[peerID]
    }

    func shortPeerID(forStablePeerID stablePeerID: PeerID) -> PeerID? {
        shortPeerIDsByStableID[stablePeerID]
    }

    func setStablePeerID(_ stablePeerID: PeerID, forShortID peerID: PeerID) {
        guard !stablePeerID.isEmpty,
              !peerID.isEmpty,
              stablePeerID != peerID,
              (stablePeerID.prefix == .empty || stablePeerID.prefix == .noise),
              peerID.prefix == .empty,
              !stablePeerID.isShort,
              !peerID.isNoiseKeyHex else {
            return
        }
        guard stablePeerIDsByShortID[peerID] != stablePeerID else { return }
        if let previousStable = stablePeerIDsByShortID[peerID],
           shortPeerIDsByStableID[previousStable] == peerID {
            shortPeerIDsByStableID.removeValue(forKey: previousStable)
        }
        if let previousShort = shortPeerIDsByStableID[stablePeerID],
           previousShort != peerID,
           stablePeerIDsByShortID[previousShort] == stablePeerID {
            stablePeerIDsByShortID.removeValue(forKey: previousShort)
        }
        stablePeerIDsByShortID[peerID] = stablePeerID
        shortPeerIDsByStableID[stablePeerID] = peerID
        stablePeerMappingRevision &+= 1
    }

    func fingerprint(for peerID: PeerID) -> String? {
        peerFingerprintsByPeerID[peerID]
    }

    func setFingerprint(_ fingerprint: String?, for peerID: PeerID) {
        if let fingerprint {
            peerFingerprintsByPeerID[peerID] = fingerprint
        } else {
            peerFingerprintsByPeerID.removeValue(forKey: peerID)
        }
    }

    func replaceFingerprintMappings(_ mappings: [PeerID: String]) {
        peerFingerprintsByPeerID = mappings
    }

    func setSelectedPrivateChatFingerprint(_ fingerprint: String?) {
        selectedPrivateChatFingerprint = fingerprint
    }

    func cachedEncryptionStatus(for peerID: PeerID) -> EncryptionStatus? {
        encryptionStatusCache[peerID]
    }

    func setCachedEncryptionStatus(_ status: EncryptionStatus, for peerID: PeerID) {
        encryptionStatusCache[peerID] = status
    }

    func invalidateEncryptionCache(for peerID: PeerID? = nil) {
        if let peerID {
            encryptionStatusCache.removeValue(forKey: peerID)
        } else {
            encryptionStatusCache.removeAll()
        }
    }

    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID) {
        if encryptionStatuses[peerID] != status {
            if let status {
                encryptionStatuses[peerID] = status
            } else {
                encryptionStatuses.removeValue(forKey: peerID)
            }
        }
        invalidateEncryptionCache(for: peerID)
    }

    func setVerifiedFingerprints(_ fingerprints: Set<String>) {
        guard verifiedFingerprints != fingerprints else { return }
        verifiedFingerprints = fingerprints
        verifiedFingerprintsRevision &+= 1
    }

    func setVerified(_ fingerprint: String, verified: Bool) {
        if verified {
            guard !verifiedFingerprints.contains(fingerprint) else { return }
            verifiedFingerprints.insert(fingerprint)
            verifiedFingerprintsRevision &+= 1
        } else {
            guard verifiedFingerprints.contains(fingerprint) else { return }
            verifiedFingerprints.remove(fingerprint)
            verifiedFingerprintsRevision &+= 1
        }
    }

    func isVerified(_ fingerprint: String) -> Bool {
        verifiedFingerprints.contains(fingerprint)
    }

    func clearAll() {
        if !encryptionStatuses.isEmpty {
            encryptionStatuses.removeAll()
        }
        if !verifiedFingerprints.isEmpty {
            verifiedFingerprints.removeAll()
            verifiedFingerprintsRevision &+= 1
        }
        peerFingerprintsByPeerID.removeAll()
        selectedPrivateChatFingerprint = nil
        if !stablePeerIDsByShortID.isEmpty {
            stablePeerIDsByShortID.removeAll()
            shortPeerIDsByStableID.removeAll()
            stablePeerMappingRevision &+= 1
        }
        encryptionStatusCache.removeAll()
    }
}
