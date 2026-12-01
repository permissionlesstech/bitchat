import BitFoundation
import Combine
import Foundation

@MainActor
final class PeerIdentityStore: ObservableObject {
    @Published private(set) var encryptionStatuses: [PeerID: EncryptionStatus] = [:]
    @Published private(set) var verifiedFingerprints: Set<String> = []

    private(set) var peerFingerprintsByPeerID: [PeerID: String] = [:]
    private(set) var selectedPrivateChatFingerprint: String?

    private var stablePeerIDsByShortID: [PeerID: PeerID] = [:]
    private var shortPeerIDsByStableID: [PeerID: PeerID] = [:]
    private(set) var stablePeerMappingRevision: UInt64 = 0
    private var encryptionStatusCache: [PeerID: EncryptionStatus] = [:]

    func stablePeerID(forShortID peerID: PeerID) -> PeerID? {
        stablePeerIDsByShortID[peerID]
    }

    func shortPeerID(forStablePeerID stablePeerID: PeerID) -> PeerID? {
        shortPeerIDsByStableID[stablePeerID]
    }

    func setStablePeerID(_ stablePeerID: PeerID, forShortID peerID: PeerID) {
        guard !stablePeerID.isEmpty, !peerID.isEmpty else { return }
        guard stablePeerIDsByShortID[peerID] != stablePeerID else { return }
        if let previousStable = stablePeerIDsByShortID[peerID],
           shortPeerIDsByStableID[previousStable] == peerID {
            shortPeerIDsByStableID.removeValue(forKey: previousStable)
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

    @discardableResult
    func migrateFingerprintMapping(
        from oldPeerID: PeerID,
        to newPeerID: PeerID,
        fallback: String? = nil
    ) -> String? {
        let fingerprint = peerFingerprintsByPeerID.removeValue(forKey: oldPeerID) ?? fallback
        if let fingerprint {
            peerFingerprintsByPeerID[newPeerID] = fingerprint
            if selectedPrivateChatFingerprint == nil {
                selectedPrivateChatFingerprint = fingerprint
            }
        }
        return fingerprint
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
    }

    func setVerified(_ fingerprint: String, verified: Bool) {
        if verified {
            guard !verifiedFingerprints.contains(fingerprint) else { return }
            verifiedFingerprints.insert(fingerprint)
        } else {
            guard verifiedFingerprints.contains(fingerprint) else { return }
            verifiedFingerprints.remove(fingerprint)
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
