//
// ClusterCoordinator.swift
// PushGatewayCore
//
// Zero-dependency Fly.io 6PN multi-region clustering for bitchat-push-gateway:
// - Discovers sibling Fly Machines via `<FLY_APP_NAME>.internal` IPv6 AAAA records
//   (or explicit `CLUSTER_PEERS` URLs for local/custom multi-node setups).
// - Replicates device registrations & unregistration tombstones in real time
//   over Fly's encrypted private 6PN mesh, with boot catch-up and periodic
//   bidirectional anti-entropy snapshot sync.
// - Assigns each pubkey deterministically to a single active machine via
//   Rendezvous (Highest Random Weight) hashing so only one machine subscribes
//   and pushes per pubkey, with automatic failover if a region goes down.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Dispatch
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux)
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
#endif

/// Deterministic Rendezvous (Highest Random Weight) hashing across active cluster nodes.
public enum RendezvousHash {
    /// Returns the winning `nodeID` for `pubkeyHex` among `nodes` (order-independent).
    public static func owner(forPubkeyHex pubkeyHex: String, nodes: [String]) -> String? {
        let uniqueNodes = Array(Set(nodes)).sorted()
        guard !uniqueNodes.isEmpty else { return nil }
        if uniqueNodes.count == 1 { return uniqueNodes[0] }

        let normalizedKey = pubkeyHex.lowercased()
        var bestNode = uniqueNodes[0]
        var bestWeight = weight(pubkeyHex: normalizedKey, nodeID: bestNode)

        for node in uniqueNodes.dropFirst() {
            let candidateWeight = weight(pubkeyHex: normalizedKey, nodeID: node)
            if compareBytes(candidateWeight, bestWeight) > 0 {
                bestWeight = candidateWeight
                bestNode = node
            }
        }
        return bestNode
    }

    public static func isOwned(pubkeyHex: String, by selfNodeID: String, in nodes: [String]) -> Bool {
        var pool = Set(nodes)
        if !selfNodeID.isEmpty {
            pool.insert(selfNodeID)
        }
        return owner(forPubkeyHex: pubkeyHex, nodes: Array(pool)) == selfNodeID
    }

    private static func weight(pubkeyHex: String, nodeID: String) -> [UInt8] {
        let input = Data("\(pubkeyHex):\(nodeID)".utf8)
        return Array(SHA256.hash(data: input))
    }

    private static func compareBytes(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        let count = min(lhs.count, rhs.count)
        for i in 0..<count {
            if lhs[i] != rhs[i] {
                return lhs[i] > rhs[i] ? 1 : -1
            }
        }
        return lhs.count == rhs.count ? 0 : (lhs.count > rhs.count ? 1 : -1)
    }
}

/// Shared-secret authentication for `/internal/*` peer replication endpoints.
public enum ClusterAuth {
    public static let headerName = "x-cluster-auth"

    public enum ClusterSecretResolution: Equatable, Sendable {
        case explicit(String)
        case derivedFallback(String, warning: String)
        case missingRequired
    }

    /// Resolves the cluster shared secret from `CLUSTER_SECRET` or falls back to `.p8` PEM
    /// derivation with a loud warning (or fails closed when `requireExplicit` is true).
    public static func resolveClusterSecret(
        explicitSecret: String?,
        privateKeyPEM: String,
        requireExplicit: Bool
    ) -> ClusterSecretResolution {
        if let explicit = explicitSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return .explicit(explicit)
        }
        if requireExplicit {
            return .missingRequired
        }
        return .derivedFallback(
            deriveToken(fromPrivateKeyPEM: privateKeyPEM),
            warning: "CLUSTER_SECRET is unset; falling back to key derivation from the APNs .p8 PEM. Configure an explicit CLUSTER_SECRET and set REQUIRE_EXPLICIT_CLUSTER_SECRET=1 in production."
        )
    }

    /// Deterministically derives a 64-char hex cluster secret from the shared APNs `.p8` PEM
    /// so all machines in the same Fly app authenticate automatically with zero extra secrets.
    public static func deriveToken(fromPrivateKeyPEM pem: String) -> String {
        let digest = SHA256.hash(data: Data("bitchat-push-cluster-v1:\(pem)".utf8))
        return NIP98Verifier.lowercaseHex(digest)
    }

    /// Constant-time string comparison to avoid timing side-channels on bearer verification.
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let ca = i < a.count ? a[i] : 0
            let cb = i < b.count ? b[i] : 0
            diff |= ca ^ cb
        }
        return diff == 0
    }
}

public struct ClusterPeer: Equatable, Hashable, Sendable {
    public let nodeID: String
    public let baseURL: URL

    public init(nodeID: String, baseURL: URL) {
        self.nodeID = nodeID
        self.baseURL = baseURL
    }

    public static func fromURL(_ url: URL) -> ClusterPeer? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let scheme = (url.scheme ?? "http").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let canonicalHost = ClusterDNS.canonicalizeIPv6(host) ?? host
        let nodeID = "\(canonicalHost):\(port)"
        return ClusterPeer(nodeID: nodeID, baseURL: url)
    }
}

public struct ClusterRegisterPayload: Codable, Equatable, Sendable {
    public let pubkey: String
    public let device: DeviceRegistration

    public init(pubkey: String, device: DeviceRegistration) {
        self.pubkey = pubkey
        self.device = device
    }
}

public struct ClusterUnregisterPayload: Codable, Equatable, Sendable {
    public let pubkey: String
    public let token: String
    public let deletedAt: Date

    public init(pubkey: String, token: String, deletedAt: Date) {
        self.pubkey = pubkey
        self.token = token
        self.deletedAt = deletedAt
    }
}

/// POSIX IPv6 DNS resolution helpers for Fly.io 6PN (`<app>.internal` and `fly-local-6pn`).
public enum ClusterDNS {
    /// Canonicalizes an IPv6 literal (RFC 5952 lowercase compressed form), returning `nil` if not IPv6.
    public static func canonicalizeIPv6(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        guard !trimmed.isEmpty else { return nil }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, trimmed, &addr) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer).lowercased()
    }

    /// Resolves all IPv6 (AAAA) addresses for `hostname` via POSIX `getaddrinfo`.
    public static func resolveIPv6Addresses(host hostname: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_INET6
        #if os(Linux)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &resultPtr) == 0, let first = resultPtr else {
            return []
        }
        defer { freeaddrinfo(first) }

        var addresses = Set<String>()
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let ptr = current {
            let info = ptr.pointee
            if info.ai_family == AF_INET6, let aiAddr = info.ai_addr {
                var sin6 = UnsafeRawPointer(aiAddr).assumingMemoryBound(to: sockaddr_in6.self).pointee
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                    addresses.insert(String(cString: buffer).lowercased())
                }
            }
            current = info.ai_next
        }
        return Array(addresses).sorted()
    }
}

public struct ClusterConfiguration: Sendable {
    public let selfPeer: ClusterPeer
    public let authToken: String
    public let syncIntervalSeconds: TimeInterval
    public let maxConsecutiveFailures: Int
    public let peerDiscovery: @Sendable () -> [ClusterPeer]

    public init(
        selfPeer: ClusterPeer,
        authToken: String,
        syncIntervalSeconds: TimeInterval = 15,
        maxConsecutiveFailures: Int = 3,
        peerDiscovery: @escaping @Sendable () -> [ClusterPeer]
    ) {
        self.selfPeer = selfPeer
        self.authToken = authToken
        self.syncIntervalSeconds = max(2, syncIntervalSeconds)
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.peerDiscovery = peerDiscovery
    }

    /// Builds a Fly.io 6PN configuration using `<appName>.internal` AAAA DNS discovery.
    public static func fly6PN(
        appName: String,
        port: UInt16,
        authToken: String,
        privateIPOverride: String? = nil,
        syncIntervalSeconds: TimeInterval = 15
    ) -> ClusterConfiguration? {
        let resolvedSelfIP: String? = {
            if let override = privateIPOverride,
               let canonical = ClusterDNS.canonicalizeIPv6(override) {
                return canonical
            }
            return ClusterDNS.resolveIPv6Addresses(host: "fly-local-6pn").first
        }()

        guard let selfIP = resolvedSelfIP,
              let selfURL = URL(string: "http://[\(selfIP)]:\(port)") else {
            return nil
        }

        let selfPeer = ClusterPeer(nodeID: selfIP, baseURL: selfURL)
        let internalHost = "\(appName).internal"
        return ClusterConfiguration(
            selfPeer: selfPeer,
            authToken: authToken,
            syncIntervalSeconds: syncIntervalSeconds,
            peerDiscovery: {
                let ips = ClusterDNS.resolveIPv6Addresses(host: internalHost)
                var peers: [ClusterPeer] = ips.compactMap { ip in
                    guard let url = URL(string: "http://[\(ip)]:\(port)") else { return nil }
                    return ClusterPeer(nodeID: ip, baseURL: url)
                }
                if !peers.contains(selfPeer) {
                    peers.append(selfPeer)
                }
                return peers
            }
        )
    }

    /// Validates transport security for static `CLUSTER_PEERS` / `CLUSTER_SELF_URL` entries:
    /// - `https://` is always allowed for any non-empty host.
    /// - Plain `http://` is ONLY permitted for encrypted Fly 6PN targets (`.internal` or
    ///   `fdaa::/16` ULA addresses) and loopback hosts (`localhost`, `127.0.0.0/8`, `::1`).
    public static func isAllowedStaticPeerURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty else {
            return false
        }
        if scheme == "https" {
            return true
        }
        guard scheme == "http" else {
            return false
        }
        var host = rawHost
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host.hasSuffix(".internal") {
            return true
        }
        if let canonicalV6 = ClusterDNS.canonicalizeIPv6(host) {
            return canonicalV6 == "::1" || canonicalV6.hasPrefix("fdaa:")
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let hostOrder = UInt32(bigEndian: addr4.s_addr)
            return (hostOrder >> 24) == 127
        }
        return false
    }

    /// Builds a static peer-list configuration (useful for local multi-node testing or custom meshes).
    /// Rejects plain `http://` URLs targeting non-6PN, non-loopback hosts.
    public static func staticPeers(
        selfURL: URL,
        peerURLs: [URL],
        authToken: String,
        syncIntervalSeconds: TimeInterval = 15
    ) -> ClusterConfiguration? {
        guard isAllowedStaticPeerURL(selfURL),
              peerURLs.allSatisfy({ isAllowedStaticPeerURL($0) }),
              let selfPeer = ClusterPeer.fromURL(selfURL) else {
            return nil
        }
        var peers = peerURLs.compactMap { ClusterPeer.fromURL($0) }
        if !peers.contains(selfPeer) {
            peers.append(selfPeer)
        }
        let snapshot = peers
        return ClusterConfiguration(
            selfPeer: selfPeer,
            authToken: authToken,
            syncIntervalSeconds: syncIntervalSeconds,
            peerDiscovery: { snapshot }
        )
    }
}

public final class ClusterCoordinator: @unchecked Sendable {
    public typealias PeerRequestSender = @Sendable (URLRequest) async throws -> (Data, Int)

    public static let defaultSyncPageLimit = RegistrationStore.defaultSyncPageLimit
    private static let maxSyncPages = 256
    /// Overlap window subtracted from `lastSeenSyncAt` during delta `seenEventIDs` syncs
    /// so clock skew and multi-hop propagation across regions never drop recent dedup keys.
    private static let seenDeltaOverlapSeconds: TimeInterval = 15 * 60
    /// Periodically run a full `seenEventIDs` anti-entropy sweep when digests still differ.
    private static let fullSeenSyncIntervalSeconds: TimeInterval = 6 * 60 * 60

    private let config: ClusterConfiguration
    private let store: RegistrationStore
    private let sendRequest: PeerRequestSender
    private let onTopologyOrStateChanged: @Sendable () -> Void
    public let syncPageLimit: Int
    private let lock = NSLock()

    private var discoveredPeers: [ClusterPeer]
    private var failureCountsByNodeID: [String: Int] = [:]
    private var lastSeenSyncAtByNodeID: [String: Date] = [:]
    private var lastFullSeenSyncAtByNodeID: [String: Date] = [:]
    private var activeNodes: [String]
    private var topologyGeneration: UInt64 = 1
    private var cachedCounts: (storeGen: UInt64, topoGen: UInt64, registered: Int, owned: Int)?
    private var roundRobinCursor = 0
    private var syncTimer: DispatchSourceTimer?
    private var isRunning = false
    private var isSyncInProgress = false

    public init(
        config: ClusterConfiguration,
        store: RegistrationStore,
        syncPageLimit: Int = ClusterCoordinator.defaultSyncPageLimit,
        sendRequest: PeerRequestSender? = nil,
        onTopologyOrStateChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.config = config
        self.store = store
        self.syncPageLimit = max(1, min(syncPageLimit, RegistrationStore.maxSyncPageLimit))
        self.onTopologyOrStateChanged = onTopologyOrStateChanged
        self.discoveredPeers = [config.selfPeer]
        self.activeNodes = [config.selfPeer.nodeID]

        if let sendRequest {
            self.sendRequest = sendRequest
        } else {
            #if os(Linux)
            let httpClient = HTTPClient.shared
            self.sendRequest = { request in
                guard let url = request.url else { throw URLError(.badURL) }
                var ahcRequest = HTTPClientRequest(url: url.absoluteString)
                ahcRequest.method = HTTPMethod(rawValue: request.httpMethod ?? "POST")
                for (name, value) in request.allHTTPHeaderFields ?? [:] {
                    ahcRequest.headers.add(name: name, value: value)
                }
                if let bodyData = request.httpBody {
                    ahcRequest.body = .bytes(ByteBuffer(bytes: bodyData))
                }
                let response = try await httpClient.execute(ahcRequest, timeout: .seconds(5))
                let collected = try await response.body.collect(upTo: 4 * 1024 * 1024)
                return (Data(collected.readableBytesView), Int(response.status.code))
            }
            #else
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.timeoutIntervalForRequest = 5
            sessionConfig.timeoutIntervalForResource = 5
            let session = URLSession(configuration: sessionConfig)
            self.sendRequest = { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                return (data, http.statusCode)
            }
            #endif
        }
    }

    public var selfNodeID: String { config.selfPeer.nodeID }
    public var authToken: String { config.authToken }

    public var activeNodeIDs: [String] {
        lock.withLock { activeNodes }
    }

    public var peerCount: Int {
        lock.withLock { activeNodes.count }
    }

    public func owns(pubkeyHex: String) -> Bool {
        let nodes = activeNodeIDs
        return RendezvousHash.isOwned(pubkeyHex: pubkeyHex, by: config.selfPeer.nodeID, in: nodes)
    }

    public func ownedPubkeys(from pubkeys: [String]) -> [String] {
        let nodes = activeNodeIDs
        return pubkeys.filter {
            RendezvousHash.isOwned(pubkeyHex: $0, by: config.selfPeer.nodeID, in: nodes)
        }
    }

    /// Returns `(registered, owned)` pubkey counts with O(1) cache hits when neither
    /// `RegistrationStore.pubkeyGeneration` nor `topologyGeneration` changed, and without
    /// sorting strings or double-locking `RegistrationStore` on cache misses.
    public func pubkeyCounts() -> (registered: Int, owned: Int) {
        let currentRegistered = store.pubkeyCount
        let storeGen = store.pubkeyGeneration
        let (topoGen, nodes, cached): (UInt64, [String], (storeGen: UInt64, topoGen: UInt64, registered: Int, owned: Int)?) = lock.withLock {
            (topologyGeneration, activeNodes, cachedCounts)
        }
        if let cached,
           cached.storeGen == storeGen,
           cached.topoGen == topoGen,
           cached.registered == currentRegistered {
            return (cached.registered, cached.owned)
        }

        if nodes.count <= 1 {
            lock.withLock {
                cachedCounts = (storeGen: storeGen, topoGen: topoGen, registered: currentRegistered, owned: currentRegistered)
            }
            return (currentRegistered, currentRegistered)
        }

        let (pubkeys, latestStoreGen) = store.unsortedRegisteredPubkeys()
        let selfID = config.selfPeer.nodeID
        var owned = 0
        for pk in pubkeys where RendezvousHash.isOwned(pubkeyHex: pk, by: selfID, in: nodes) {
            owned += 1
        }
        lock.withLock {
            cachedCounts = (storeGen: latestStoreGen, topoGen: topoGen, registered: pubkeys.count, owned: owned)
        }
        return (pubkeys.count, owned)
    }

    public func ownedPubkeyCount() -> Int {
        pubkeyCounts().owned
    }

    public func start() {
        lock.withLock {
            guard !isRunning else { return }
            isRunning = true

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            let intervalMs = Int(config.syncIntervalSeconds * 1000)
            timer.schedule(
                deadline: .now() + .milliseconds(intervalMs),
                repeating: .milliseconds(intervalMs)
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                Task {
                    await self.refreshDiscoveryAndSync(syncAllPeers: false)
                }
            }
            timer.resume()
            syncTimer = timer
        }

        // Immediately discover peers and pull snapshots on boot so cloned/restarted
        // machines catch up before taking ownership of their pubkey shard.
        Task {
            await self.refreshDiscoveryAndSync(syncAllPeers: true)
        }
    }

    public func stop() {
        let timer: DispatchSourceTimer? = lock.withLock {
            isRunning = false
            let t = syncTimer
            syncTimer = nil
            return t
        }
        timer?.cancel()
    }

    /// Re-runs peer discovery, updates Rendezvous ownership, and runs bidirectional
    /// snapshot anti-entropy sync with either all peers (on boot) or one round-robin peer.
    /// Skips overlapping invocations while a prior sync round is still in flight so slow
    /// high-RTT peers can never stack concurrent full-store copies in memory.
    public func refreshDiscoveryAndSync(syncAllPeers: Bool = false) async {
        let acquired: Bool = lock.withLock {
            guard !isSyncInProgress else { return false }
            isSyncInProgress = true
            return true
        }
        guard acquired else { return }
        defer {
            lock.withLock { isSyncInProgress = false }
        }

        let peers = config.peerDiscovery()
        let (topologyChanged, peersToSync) = updateDiscoveredPeers(peers, selectAll: syncAllPeers)

        var stateChanged = false
        for peer in peersToSync {
            let changed = await syncWithPeer(peer)
            if changed {
                stateChanged = true
            }
        }

        let postSyncTopologyChanged = recomputeActiveNodes()
        if topologyChanged || postSyncTopologyChanged || stateChanged {
            onTopologyOrStateChanged()
        }
    }

    /// Best-effort real-time fan-out of a new or refreshed registration to all other peers.
    public func replicateRegister(pubkeyHex: String, device: DeviceRegistration) async {
        let targets = otherPeersSnapshot()
        guard !targets.isEmpty else { return }
        let payload = ClusterRegisterPayload(pubkey: pubkeyHex.lowercased(), device: device)
        guard let body = try? JSONEncoder().encode(payload) else { return }

        await withTaskGroup(of: Void.self) { group in
            for peer in targets {
                group.addTask { [self] in
                    await self.sendMutation(path: "/internal/register", body: body, to: peer)
                }
            }
        }
        if recomputeActiveNodes() {
            onTopologyOrStateChanged()
        }
    }

    /// Best-effort real-time fan-out of an unregistration tombstone to all other peers.
    public func replicateUnregister(pubkeyHex: String, token: String, deletedAt: Date) async {
        let targets = otherPeersSnapshot()
        guard !targets.isEmpty else { return }
        let payload = ClusterUnregisterPayload(
            pubkey: pubkeyHex.lowercased(),
            token: token,
            deletedAt: deletedAt
        )
        guard let body = try? JSONEncoder().encode(payload) else { return }

        await withTaskGroup(of: Void.self) { group in
            for peer in targets {
                group.addTask { [self] in
                    await self.sendMutation(path: "/internal/unregister", body: body, to: peer)
                }
            }
        }
        if recomputeActiveNodes() {
            onTopologyOrStateChanged()
        }
    }

    private func otherPeersSnapshot() -> [ClusterPeer] {
        lock.withLock {
            discoveredPeers.filter { $0.nodeID != config.selfPeer.nodeID }
        }
    }

    private func updateDiscoveredPeers(
        _ rawPeers: [ClusterPeer],
        selectAll: Bool
    ) -> (topologyChanged: Bool, peersToSync: [ClusterPeer]) {
        lock.withLock {
            var uniqueByID: [String: ClusterPeer] = [config.selfPeer.nodeID: config.selfPeer]
            for peer in rawPeers {
                uniqueByID[peer.nodeID] = peer
            }
            let sortedPeers = uniqueByID.values.sorted { $0.nodeID < $1.nodeID }
            discoveredPeers = sortedPeers

            // Drop failure and sync tracking for peers no longer present in DNS.
            let knownIDs = Set(uniqueByID.keys)
            failureCountsByNodeID = failureCountsByNodeID.filter { knownIDs.contains($0.key) }
            lastSeenSyncAtByNodeID = lastSeenSyncAtByNodeID.filter { knownIDs.contains($0.key) }
            lastFullSeenSyncAtByNodeID = lastFullSeenSyncAtByNodeID.filter { knownIDs.contains($0.key) }

            let topologyChanged = recomputeActiveNodesLocked()
            let others = sortedPeers.filter { $0.nodeID != config.selfPeer.nodeID }
            guard !others.isEmpty else {
                return (topologyChanged, [])
            }

            if selectAll {
                return (topologyChanged, others)
            }

            let idx = roundRobinCursor % others.count
            roundRobinCursor = (roundRobinCursor + 1) % others.count
            // Always also probe any currently evicted peer so it rejoins promptly when healthy.
            var selected: [ClusterPeer] = [others[idx]]
            for peer in others where (failureCountsByNodeID[peer.nodeID] ?? 0) >= config.maxConsecutiveFailures {
                if !selected.contains(peer) {
                    selected.append(peer)
                }
            }
            return (topologyChanged, selected)
        }
    }

    private func recomputeActiveNodes() -> Bool {
        lock.withLock { recomputeActiveNodesLocked() }
    }

    private func recomputeActiveNodesLocked() -> Bool {
        var next = discoveredPeers
            .filter { peer in
                peer.nodeID == config.selfPeer.nodeID
                    || (failureCountsByNodeID[peer.nodeID] ?? 0) < config.maxConsecutiveFailures
            }
            .map(\.nodeID)
            .sorted()
        if !next.contains(config.selfPeer.nodeID) {
            next.append(config.selfPeer.nodeID)
            next.sort()
        }
        let changed = next != activeNodes
        activeNodes = next
        if changed {
            topologyGeneration &+= 1
        }
        return changed
    }

    private func recordSuccess(for peer: ClusterPeer) {
        lock.withLock {
            failureCountsByNodeID[peer.nodeID] = 0
        }
    }

    private func recordSyncSuccess(for peer: ClusterPeer, at syncTime: Date, syncedFullSeen: Bool) {
        lock.withLock {
            failureCountsByNodeID[peer.nodeID] = 0
            lastSeenSyncAtByNodeID[peer.nodeID] = syncTime
            if syncedFullSeen {
                lastFullSeenSyncAtByNodeID[peer.nodeID] = syncTime
            }
        }
    }

    private func recordFailure(for peer: ClusterPeer) {
        lock.withLock {
            let failures = (failureCountsByNodeID[peer.nodeID] ?? 0) + 1
            failureCountsByNodeID[peer.nodeID] = failures
            if failures >= config.maxConsecutiveFailures {
                // Force a full anti-entropy sweep once an evicted peer recovers.
                lastSeenSyncAtByNodeID.removeValue(forKey: peer.nodeID)
                lastFullSeenSyncAtByNodeID.removeValue(forKey: peer.nodeID)
            }
        }
    }

    private func makeInternalRequest(path: String, body: Data, to peer: ClusterPeer) -> URLRequest? {
        guard let url = URL(string: path, relativeTo: peer.baseURL)?.absoluteURL else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(config.authToken, forHTTPHeaderField: ClusterAuth.headerName)
        request.httpBody = body
        return request
    }

    private func sendMutation(path: String, body: Data, to peer: ClusterPeer) async {
        guard let request = makeInternalRequest(path: path, body: body, to: peer) else { return }
        do {
            let (_, status) = try await sendRequest(request)
            if (200..<300).contains(status) {
                recordSuccess(for: peer)
            } else {
                recordFailure(for: peer)
            }
        } catch {
            recordFailure(for: peer)
        }
    }

    private func syncWithPeer(_ peer: ClusterPeer) async -> Bool {
        let syncNow = store.currentTime()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 0. Lightweight digest probe (`pull: false`, `pushSnapshot: nil`).
        //    - Modern peers return per-section SHA-256 multiset digests (~290 bytes), allowing
        //      converged peers to finish in 1 tiny round-trip and diverged peers to sync ONLY
        //      the differing section(s) (with timestamp deltas for `seenEventIDs`).
        //    - Older peers ignore unknown fields and return `digests: nil`, falling back cleanly
        //      to full paginated sync during rolling deploys.
        let probePayload = ClusterSyncRequest(
            paginated: true,
            pushSnapshot: nil,
            pull: false,
            cursor: nil,
            limit: syncPageLimit
        )
        guard let probeBody = try? encoder.encode(probePayload),
              let probeReq = makeInternalRequest(path: "/internal/sync", body: probeBody, to: peer) else {
            return false
        }

        let remoteDigests: ClusterSyncDigests?
        do {
            let (data, status) = try await sendRequest(probeReq)
            guard (200..<300).contains(status),
                  let decoded = try? decoder.decode(ClusterSyncResponse.self, from: data) else {
                recordFailure(for: peer)
                return false
            }
            remoteDigests = decoded.digests
        } catch {
            recordFailure(for: peer)
            return false
        }

        let syncDevices: Bool
        let syncTombstones: Bool
        let syncSeenEvents: Bool
        if let remoteDigests {
            let localDigests = store.syncDigests(now: syncNow)
            syncDevices = remoteDigests.devices != localDigests.devices
            syncTombstones = remoteDigests.tombstones != localDigests.tombstones
            syncSeenEvents = remoteDigests.seenEvents != localDigests.seenEvents
            if !syncDevices && !syncTombstones && !syncSeenEvents {
                recordSyncSuccess(for: peer, at: syncNow, syncedFullSeen: true)
                return false
            }
        } else {
            syncDevices = true
            syncTombstones = true
            syncSeenEvents = true
        }

        let seenSince: Date?
        if syncSeenEvents && remoteDigests != nil {
            let (lastSeen, lastFull): (Date?, Date?) = lock.withLock {
                (lastSeenSyncAtByNodeID[peer.nodeID], lastFullSeenSyncAtByNodeID[peer.nodeID])
            }
            if let lastSeen,
               let lastFull,
               syncNow >= lastSeen,
               syncNow.timeIntervalSince(lastFull) < Self.fullSeenSyncIntervalSeconds {
                seenSince = lastSeen.addingTimeInterval(-Self.seenDeltaOverlapSeconds)
            } else {
                seenSince = nil
            }
        } else {
            seenSince = nil
        }

        let encodedPushRequests = store.encodedPushSyncRequests(
            includeDevices: syncDevices,
            includeTombstones: syncTombstones,
            includeSeenEvents: syncSeenEvents,
            seenSince: seenSince,
            limit: syncPageLimit,
            now: syncNow
        )
        guard let initialBody = encodedPushRequests.first,
              let initialReq = makeInternalRequest(path: "/internal/sync", body: initialBody, to: peer) else {
            return false
        }

        var mergedAnyChange = false

        // 1. Exchange local page 0 and pull remote page 0 in a single round-trip.
        let firstResponse: ClusterSyncResponse
        do {
            let (data, status) = try await sendRequest(initialReq)
            guard (200..<300).contains(status),
                  let decoded = try? decoder.decode(ClusterSyncResponse.self, from: data) else {
                recordFailure(for: peer)
                return false
            }
            firstResponse = decoded
            if store.merge(snapshot: firstResponse.asSnapshot, now: syncNow) {
                mergedAnyChange = true
            }
        } catch {
            recordFailure(for: peer)
            return false
        }

        // 2. Push any remaining pre-encoded local snapshot pages (`pull: false` keeps responses tiny).
        if encodedPushRequests.count > 1 {
            for pushBody in encodedPushRequests.dropFirst() {
                guard let pushReq = makeInternalRequest(path: "/internal/sync", body: pushBody, to: peer) else {
                    recordFailure(for: peer)
                    return mergedAnyChange
                }
                do {
                    let (_, status) = try await sendRequest(pushReq)
                    guard (200..<300).contains(status) else {
                        recordFailure(for: peer)
                        return mergedAnyChange
                    }
                } catch {
                    recordFailure(for: peer)
                    return mergedAnyChange
                }
            }
        }

        // 3. Pull any remaining remote snapshot pages until `nextCursor == nil`.
        let reqIncludeDevices: Bool? = syncDevices ? nil : false
        let reqIncludeTombstones: Bool? = syncTombstones ? nil : false
        let reqIncludeSeenEvents: Bool? = syncSeenEvents ? nil : false
        var cursor = firstResponse.nextCursor
        var pullCount = 1
        while let activeCursor = cursor, pullCount < Self.maxSyncPages {
            let pullPayload = ClusterSyncRequest(
                paginated: true,
                pushSnapshot: nil,
                pull: true,
                cursor: activeCursor,
                limit: syncPageLimit,
                includeDevices: reqIncludeDevices,
                includeTombstones: reqIncludeTombstones,
                includeSeenEvents: reqIncludeSeenEvents,
                seenSince: seenSince
            )
            guard let pullBody = try? encoder.encode(pullPayload),
                  let pullReq = makeInternalRequest(path: "/internal/sync", body: pullBody, to: peer) else {
                recordFailure(for: peer)
                return mergedAnyChange
            }
            do {
                let (data, status) = try await sendRequest(pullReq)
                guard (200..<300).contains(status),
                      let pageResp = try? decoder.decode(ClusterSyncResponse.self, from: data) else {
                    recordFailure(for: peer)
                    return mergedAnyChange
                }
                if store.merge(snapshot: pageResp.asSnapshot, now: syncNow) {
                    mergedAnyChange = true
                }
                if pageResp.nextCursor == activeCursor {
                    break
                }
                cursor = pageResp.nextCursor
                pullCount += 1
            } catch {
                recordFailure(for: peer)
                return mergedAnyChange
            }
        }

        recordSyncSuccess(for: peer, at: syncNow, syncedFullSeen: !syncSeenEvents || seenSince == nil)
        return mergedAnyChange
    }
}
