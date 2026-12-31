import BitFoundation
import Foundation
import Synchronization

struct BLEPeerInfo: Equatable, Sendable {
    let peerID: PeerID
    var nickname: String
    var isConnected: Bool
    var noisePublicKey: Data?
    var signingPublicKey: Data?
    var isVerifiedNickname: Bool
    var lastSeen: Date
    var capabilities: PeerCapabilities = []
    /// Rendezvous cell from the peer's announce when it advertises `.bridge`.
    var bridgeGeohash: String?
    /// The peer's own timestamp on the announce that set the fields above.
    var announceTimestamp: UInt64?
}

struct BLEPeerAnnounceUpdate: Equatable {
    let isNewPeer: Bool
    let wasDisconnected: Bool
    let previousNickname: String?
    let didChangeObservableState: Bool
    /// The peer sent this announce before the one already applied, so only
    /// presence was updated.
    let isOutdated: Bool

    init(
        isNewPeer: Bool,
        wasDisconnected: Bool,
        previousNickname: String?,
        didChangeObservableState: Bool = true,
        isOutdated: Bool = false
    ) {
        self.isNewPeer = isNewPeer
        self.wasDisconnected = wasDisconnected
        self.previousNickname = previousNickname
        self.didChangeObservableState = didChangeObservableState
        self.isOutdated = isOutdated
    }
}

struct BLERemovedPeer: Equatable {
    let peerID: PeerID
    let nickname: String
}

struct BLEPeerConnectivityChanges: Equatable {
    var disconnectedPeerIDs: [PeerID] = []
    var removedPeers: [BLERemovedPeer] = []
}

struct BLEPeerRegistry: Sendable {
    private var peers: [PeerID: BLEPeerInfo] = [:]
    private(set) var connectedCount: Int = 0
    /// Wall-clock time when `connectedCount` last dropped from >0 to 0.
    /// Cleared to `nil` whenever at least one peer is connected. Recorded
    /// synchronously with the registry mutation so suspended-app notification
    /// resets still fire even if iOS suspends before a MainActor task runs.
    private(set) var lastAllPeersDisconnectedAt: Date? = nil
    /// Most recent completed `>0 -> 0 -> >0` empty-mesh interval, preserved
    /// after reconnect so MainActor can observe how long the mesh stayed empty
    /// even if iOS suspended between disconnect and reconnect.
    private(set) var lastCompletedEmptyInterval: MeshEmptyInterval? = nil

    var isEmpty: Bool {
        peers.isEmpty
    }

    var count: Int {
        peers.count
    }

    var peerIDs: [PeerID] {
        Array(peers.keys)
    }

    private mutating func setPeer(_ info: BLEPeerInfo, for key: PeerID, now: Date = Date()) {
        let previousCount = connectedCount
        let wasConnected = peers[key]?.isConnected ?? false
        if wasConnected != info.isConnected {
            connectedCount += info.isConnected ? 1 : -1
        }
        peers[key] = info
        updateDisconnectTransitionTimestamp(previousCount: previousCount, now: now)
    }

    private mutating func updateDisconnectTransitionTimestamp(previousCount: Int, now: Date) {
        if previousCount == 0 && connectedCount > 0 {
            if let disconnectedAt = lastAllPeersDisconnectedAt {
                lastCompletedEmptyInterval = MeshEmptyInterval(
                    disconnectedAt: disconnectedAt,
                    reconnectedAt: now
                )
            }
            lastAllPeersDisconnectedAt = nil
        } else if connectedCount > 0 {
            lastAllPeersDisconnectedAt = nil
        } else if previousCount > 0 && connectedCount == 0 {
            lastAllPeersDisconnectedAt = now
        }
    }

    var connectedPeerIDs: [PeerID] {
        var result: [PeerID] = []
        for peer in peers.values where peer.isConnected {
            result.append(peer.peerID)
        }
        return result
    }

    var connectedRoutingData: [Data] {
        var result: [Data] = []
        for peer in peers.values where peer.isConnected {
            if let data = peer.peerID.routingData {
                result.append(data)
            }
        }
        return result
    }

    var snapshotByID: [PeerID: BLEPeerInfo] {
        peers
    }

    mutating func removeAll(now: Date = Date()) {
        let previousCount = connectedCount
        peers.removeAll()
        connectedCount = 0
        lastCompletedEmptyInterval = nil
        updateDisconnectTransitionTimestamp(previousCount: previousCount, now: now)
    }

    func info(for peerID: PeerID) -> BLEPeerInfo? {
        peers[peerID.toShort()]
    }

    mutating func upsert(_ info: BLEPeerInfo) {
        setPeer(info, for: info.peerID, now: info.lastSeen)
    }

    @discardableResult
    mutating func remove(_ peerID: PeerID, now: Date = Date()) -> BLEPeerInfo? {
        let previousCount = connectedCount
        guard let removed = peers.removeValue(forKey: peerID) else { return nil }
        if removed.isConnected {
            connectedCount -= 1
        }
        updateDisconnectTransitionTimestamp(previousCount: previousCount, now: now)
        return removed
    }

    func isConnected(_ peerID: PeerID) -> Bool {
        peers[peerID.toShort()]?.isConnected ?? false
    }

    func isReachable(_ peerID: PeerID, now: Date) -> Bool {
        let shortID = peerID.toShort()
        let meshAttached = connectedCount > 0
        guard let info = peers[shortID] else { return false }
        if info.isConnected { return true }
        guard meshAttached else { return false }

        let retention: TimeInterval = info.isVerifiedNickname
            ? TransportConfig.bleReachabilityRetentionVerifiedSeconds
            : TransportConfig.bleReachabilityRetentionUnverifiedSeconds
        return now.timeIntervalSince(info.lastSeen) <= retention
    }

    func nickname(for peerID: PeerID, connectedOnly: Bool) -> String? {
        guard let peer = peers[peerID.toShort()] else { return nil }
        if connectedOnly && !peer.isConnected { return nil }
        return peer.nickname
    }

    func fingerprint(for peerID: PeerID) -> String? {
        peers[peerID.toShort()]?.noisePublicKey?.sha256Fingerprint()
    }

    func capabilities(for peerID: PeerID) -> PeerCapabilities {
        peers[peerID.toShort()]?.capabilities ?? []
    }

    /// Peers whose last verified announce advertised the given capability.
    func peers(advertising capability: PeerCapabilities) -> [PeerID] {
        peers.values.filter { $0.capabilities.contains(capability) }.map(\.peerID)
    }

    /// A rendezvous cell advertised by a reachable bridge-capable peer, if one
    /// is known — lets location-less devices join the island's rendezvous.
    /// Prefers the most recently seen reachable peer (tie-breaking by peer ID)
    /// so selection is deterministic.
    func advertisedBridgeGeohash(now: Date) -> String? {
        peers.values
            .filter {
                $0.capabilities.contains(.bridge)
                    && $0.bridgeGeohash != nil
                    && isReachable($0.peerID, now: now)
            }
            .max { lhs, rhs in
                if lhs.lastSeen != rhs.lastSeen {
                    return lhs.lastSeen < rhs.lastSeen
                }
                return lhs.peerID.id > rhs.peerID.id
            }?
            .bridgeGeohash
    }

    func displayNicknames(selfNickname: String) -> [PeerID: String] {
        let connected = peers.filter { $0.value.isConnected }
        let tuples = connected.map { ($0.key, $0.value.nickname, true) }
        return PeerDisplayNameResolver.resolve(tuples, selfNickname: selfNickname)
    }

    func transportSnapshots(selfNickname: String) -> [TransportPeerSnapshot] {
        let snapshot = Array(peers.values)
        let resolvedNames = PeerDisplayNameResolver.resolve(
            snapshot.map { ($0.peerID, $0.nickname, $0.isConnected) },
            selfNickname: selfNickname
        )
        return snapshot.map { info in
            TransportPeerSnapshot(
                peerID: info.peerID,
                nickname: resolvedNames[info.peerID] ?? info.nickname,
                isConnected: info.isConnected,
                noisePublicKey: info.noisePublicKey,
                lastSeen: info.lastSeen,
                isVerified: info.isVerifiedNickname
            )
        }
    }

    mutating func markDisconnected(_ peerID: PeerID, now: Date = Date()) {
        guard var info = peers[peerID] else { return }
        info.isConnected = false
        setPeer(info, for: peerID, now: now)
    }

    /// Flips an already-known peer to connected. Returns false when the peer
    /// is unknown or already connected (nothing changed).
    @discardableResult
    mutating func markConnected(_ peerID: PeerID, now: Date = Date()) -> Bool {
        guard var info = peers[peerID], !info.isConnected else { return false }
        info.isConnected = true
        setPeer(info, for: peerID, now: now)
        return true
    }

    mutating func updateLastSeen(_ peerID: PeerID, at date: Date) {
        guard var peer = peers[peerID] else { return }
        peer.lastSeen = date
        peers[peerID] = peer
    }

    /// Replaces the announcement signing key only after the surrounding Noise
    /// session proved possession of this peer's static key. A different key
    /// starts a new announce order: the applied timestamp belongs to an
    /// announce that the old key signed.
    mutating func bindAuthenticatedSigningPublicKey(_ key: Data, for peerID: PeerID) {
        guard var peer = peers[peerID.toShort()] else { return }
        if peer.signingPublicKey != key {
            peer.announceTimestamp = nil
        }
        peer.signingPublicKey = key
        peers[peer.peerID] = peer
    }

    /// Applies a verified announce to the registry.
    ///
    /// TOFU signing-key pinning: once a signing key has been bound to this
    /// peer entry, an announce carrying a *different* signing key is refused
    /// (returns `nil`) and the existing record is left untouched. PeerIDs are
    /// derived from the (public) noise key, so without pinning an attacker
    /// could replay a victim's noiseKey/peerID with their own signing key and
    /// silently take over the victim's mesh identity and nickname.
    ///
    /// Announces can arrive out of order, for example in a sync reply. One that
    /// the peer sent before the announce already applied updates presence only
    /// and keeps the newer nickname, capabilities and bridge cell. If a peer's
    /// clock steps back, its announces look old until it passes the applied
    /// timestamp. Ingress accepts at most `bleMaxTimestampSkewMs` of future skew,
    /// so a clock set right catches up within that time.
    mutating func upsertVerifiedAnnounce(
        peerID: PeerID,
        nickname: String,
        noisePublicKey: Data,
        signingPublicKey: Data?,
        isConnected: Bool,
        now: Date,
        capabilities: PeerCapabilities? = nil,
        bridgeGeohash: String? = nil,
        announceTimestamp: UInt64? = nil
    ) -> BLEPeerAnnounceUpdate? {
        let existing = peers[peerID]

        if let pinnedSigningKey = existing?.signingPublicKey,
           let announcedSigningKey = signingPublicKey,
           pinnedSigningKey != announcedSigningKey {
            return nil
        }

        var normalizedNickname = nickname.normalizedNickname
        let effectiveSigningKey = signingPublicKey ?? existing?.signingPublicKey
        var effectiveCapabilities = capabilities ?? []
        var bridgeGeohash = bridgeGeohash
        var effectiveTimestamp = announceTimestamp ?? existing?.announceTimestamp
        var isOutdated = false
        if let existing,
           let announceTimestamp,
           let appliedTimestamp = existing.announceTimestamp,
           announceTimestamp < appliedTimestamp {
            isOutdated = true
            normalizedNickname = existing.nickname
            effectiveCapabilities = existing.capabilities
            bridgeGeohash = existing.bridgeGeohash
            effectiveTimestamp = appliedTimestamp
        }
        let didChangeObservableState: Bool
        if let existing {
            didChangeObservableState = existing.nickname != normalizedNickname
                || existing.isConnected != isConnected
                || existing.noisePublicKey != noisePublicKey
                || existing.signingPublicKey != effectiveSigningKey
                || !existing.isVerifiedNickname
                || existing.capabilities != effectiveCapabilities
                || existing.bridgeGeohash != bridgeGeohash
        } else {
            didChangeObservableState = true
        }

        let update = BLEPeerAnnounceUpdate(
            isNewPeer: existing == nil,
            wasDisconnected: existing?.isConnected == false,
            previousNickname: existing?.nickname,
            didChangeObservableState: didChangeObservableState,
            isOutdated: isOutdated
        )

        setPeer(
            BLEPeerInfo(
                peerID: existing?.peerID ?? peerID,
                nickname: normalizedNickname,
                isConnected: isConnected,
                noisePublicKey: noisePublicKey,
                // Never drop an already-pinned signing key.
                signingPublicKey: effectiveSigningKey,
                isVerifiedNickname: true,
                lastSeen: now,
                capabilities: effectiveCapabilities,
                bridgeGeohash: bridgeGeohash,
                announceTimestamp: effectiveTimestamp
            ),
            for: peerID,
            now: now
        )

        return update
    }

    mutating func reconcileConnectivity(
        now: Date,
        linkStates: [PeerID: BLEDirectLinkState]
    ) -> BLEPeerConnectivityChanges {
        var changes = BLEPeerConnectivityChanges()

        for (peerID, peer) in Array(peers) {
            let age = now.timeIntervalSince(peer.lastSeen)
            let retention: TimeInterval = peer.isVerifiedNickname
                ? TransportConfig.bleReachabilityRetentionVerifiedSeconds
                : TransportConfig.bleReachabilityRetentionUnverifiedSeconds

            if peer.isConnected && age > TransportConfig.blePeerInactivityTimeoutSeconds {
                let state = linkStates[peerID] ?? .none
                if !state.isConnected {
                    var updated = peer
                    updated.isConnected = false
                    setPeer(updated, for: peerID, now: now)
                    changes.disconnectedPeerIDs.append(peerID)
                }
            }

            if !peer.isConnected && age > retention {
                _ = remove(peerID, now: now)
                changes.removedPeers.append(BLERemovedPeer(peerID: peerID, nickname: peer.nickname))
            }
        }

        return changes
    }
}


// MARK: - Lock-Backed Shared Registry Store

/// Lock-backed shared ownership of the peer registry, readable from any
/// queue or the main actor without hopping onto a transport queue.
final class BLEPeerRegistryStore: Sendable {
    private let registry = Mutex(BLEPeerRegistry())

    func read<T>(_ body: (BLEPeerRegistry) -> sending T) -> T {
        registry.withLock { body($0) }
    }

    func mutate<T>(_ body: (inout BLEPeerRegistry) -> sending T) -> T {
        registry.withLock { body(&$0) }
    }

    // MARK: - Single-question reads

    var peerIDs: [PeerID] { read { $0.peerIDs } }
    var connectedCount: Int { read { $0.connectedCount } }
    var lastAllPeersDisconnectedAt: Date? { read { $0.lastAllPeersDisconnectedAt } }
    var lastCompletedEmptyInterval: MeshEmptyInterval? { read { $0.lastCompletedEmptyInterval } }
    var connectedPeerIDs: [PeerID] { read { $0.connectedPeerIDs } }
    var connectedRoutingData: [Data] { read { $0.connectedRoutingData } }
    var snapshotByID: [PeerID: BLEPeerInfo] { read { $0.snapshotByID } }

    func info(for peerID: PeerID) -> BLEPeerInfo? {
        read { $0.info(for: peerID) }
    }

    func isConnected(_ peerID: PeerID) -> Bool {
        read { $0.isConnected(peerID) }
    }

    func isReachable(_ peerID: PeerID, now: Date) -> Bool {
        read { $0.isReachable(peerID, now: now) }
    }

    func nickname(for peerID: PeerID, connectedOnly: Bool) -> String? {
        read { $0.nickname(for: peerID, connectedOnly: connectedOnly) }
    }

    func fingerprint(for peerID: PeerID) -> String? {
        read { $0.fingerprint(for: peerID) }
    }

    func capabilities(for peerID: PeerID) -> PeerCapabilities {
        read { $0.capabilities(for: peerID) }
    }

    func advertisedBridgeGeohash(now: Date) -> String? {
        read { $0.advertisedBridgeGeohash(now: now) }
    }

    func displayNicknames(selfNickname: String) -> [PeerID: String] {
        read { $0.displayNicknames(selfNickname: selfNickname) }
    }

    func transportSnapshots(selfNickname: String) -> [TransportPeerSnapshot] {
        read { $0.transportSnapshots(selfNickname: selfNickname) }
    }

    func reachablePeers(advertising capability: PeerCapabilities, now: Date) -> [PeerID] {
        read { registry in
            registry.peers(advertising: capability)
                .filter { registry.isReachable($0, now: now) }
        }
    }

    func verifiedReachablePeersWithNoiseKeys(now: Date) -> [(peerID: PeerID, noiseKey: Data)] {
        read { registry in
            registry.snapshotByID.values.compactMap { info in
                guard info.isVerifiedNickname,
                      let key = info.noisePublicKey,
                      registry.isReachable(info.peerID, now: now) else { return nil }
                return (info.peerID, key)
            }
        }
    }
}
