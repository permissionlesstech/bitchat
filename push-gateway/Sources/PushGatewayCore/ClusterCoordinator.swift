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
    /// Returns a canonical deduplicated, sorted node list suitable for repeated lookups.
    public static func normalizedNodes(_ nodes: [String], including selfNodeID: String? = nil) -> [String] {
        var pool = Set(nodes)
        if let selfNodeID, !selfNodeID.isEmpty {
            pool.insert(selfNodeID)
        }
        return pool.sorted()
    }

    /// Returns the winning `nodeID` for `pubkeyHex` among `nodes` (order-independent).
    public static func owner(forPubkeyHex pubkeyHex: String, nodes: [String]) -> String? {
        owner(forPubkeyHex: pubkeyHex, sortedUniqueNodes: normalizedNodes(nodes))
    }

    /// Fast-path HRW owner lookup using a pre-deduplicated, pre-sorted node list (no sorting per key).
    public static func owner(forPubkeyHex pubkeyHex: String, sortedUniqueNodes uniqueNodes: [String]) -> String? {
        guard !uniqueNodes.isEmpty else { return nil }
        if uniqueNodes.count == 1 { return uniqueNodes[0] }

        let normalizedKey = pubkeyHex.lowercased()
        var bestNode = uniqueNodes[0]
        var bestWeight = weightDigest(pubkeyHex: normalizedKey, nodeID: bestNode)

        for node in uniqueNodes.dropFirst() {
            let candidateWeight = weightDigest(pubkeyHex: normalizedKey, nodeID: node)
            if compareDigests(candidateWeight, bestWeight) > 0 {
                bestWeight = candidateWeight
                bestNode = node
            }
        }
        return bestNode
    }

    public static func isOwned(pubkeyHex: String, by selfNodeID: String, in nodes: [String]) -> Bool {
        let sortedNodes = normalizedNodes(nodes, including: selfNodeID)
        return isOwned(pubkeyHex: pubkeyHex, by: selfNodeID, sortedUniqueNodes: sortedNodes)
    }

    public static func isOwned(pubkeyHex: String, by selfNodeID: String, sortedUniqueNodes: [String]) -> Bool {
        owner(forPubkeyHex: pubkeyHex, sortedUniqueNodes: sortedUniqueNodes) == selfNodeID
    }

    private static func weightDigest(pubkeyHex: String, nodeID: String) -> SHA256.Digest {
        var hasher = SHA256()
        var pk = pubkeyHex
        pk.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        let colon: UInt8 = 0x3A // ":"
        withUnsafeBytes(of: colon) { hasher.update(bufferPointer: $0) }
        var nid = nodeID
        nid.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        return hasher.finalize()
    }

    private static func compareDigests(_ lhs: SHA256.Digest, _ rhs: SHA256.Digest) -> Int {
        lhs.withUnsafeBytes { a in
            rhs.withUnsafeBytes { b in
                let count = min(a.count, b.count)
                for i in 0..<count {
                    if a[i] != b[i] {
                        return a[i] > b[i] ? 1 : -1
                    }
                }
                return a.count == b.count ? 0 : (a.count > b.count ? 1 : -1)
            }
        }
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
        let utf8Bytes = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
        return String(bytes: utf8Bytes, encoding: .utf8)?.lowercased()
    }

    /// Resolves all IPv6 (AAAA) addresses for `hostname` via POSIX `getaddrinfo`.
    /// Returns `nil` when `getaddrinfo != 0` (lookup error) so callers can distinguish
    /// transient DNS failures from an authoritative empty response (`[]`).
    public static func resolveIPv6Addresses(host hostname: String) -> [String]? {
        var hints = addrinfo()
        hints.ai_family = AF_INET6
        #if os(Linux)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(hostname, nil, &hints, &resultPtr)
        guard rc == 0 else {
            return nil
        }
        guard let first = resultPtr else {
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
                    let utf8Bytes = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
                    if let ip = String(bytes: utf8Bytes, encoding: .utf8) {
                        addresses.insert(ip.lowercased())
                    }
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
    public let maxConsecutiveDNSMisses: Int
    public let suspectProbeIntervalSeconds: TimeInterval
    public let peerDiscovery: @Sendable () -> [ClusterPeer]
    internal let peerDiscoveryWithError: @Sendable () -> [ClusterPeer]?

    public init(
        selfPeer: ClusterPeer,
        authToken: String,
        syncIntervalSeconds: TimeInterval = 15,
        maxConsecutiveFailures: Int = 3,
        maxConsecutiveDNSMisses: Int = 2,
        suspectProbeIntervalSeconds: TimeInterval = 5.0,
        peerDiscovery: @escaping @Sendable () -> [ClusterPeer]
    ) {
        self.selfPeer = selfPeer
        self.authToken = authToken
        self.syncIntervalSeconds = max(2, syncIntervalSeconds)
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.maxConsecutiveDNSMisses = max(1, maxConsecutiveDNSMisses)
        self.suspectProbeIntervalSeconds = max(0.02, suspectProbeIntervalSeconds)
        self.peerDiscovery = peerDiscovery
        self.peerDiscoveryWithError = { peerDiscovery() }
    }

    /// Initializer accepting a fallible peer discovery closure (`nil` indicates a transient DNS
    /// lookup error rather than an authoritative empty response).
    public init(
        selfPeer: ClusterPeer,
        authToken: String,
        syncIntervalSeconds: TimeInterval = 15,
        maxConsecutiveFailures: Int = 3,
        maxConsecutiveDNSMisses: Int = 2,
        suspectProbeIntervalSeconds: TimeInterval = 5.0,
        falliblePeerDiscovery: @escaping @Sendable () -> [ClusterPeer]?
    ) {
        self.selfPeer = selfPeer
        self.authToken = authToken
        self.syncIntervalSeconds = max(2, syncIntervalSeconds)
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.maxConsecutiveDNSMisses = max(1, maxConsecutiveDNSMisses)
        self.suspectProbeIntervalSeconds = max(0.02, suspectProbeIntervalSeconds)
        self.peerDiscovery = { falliblePeerDiscovery() ?? [] }
        self.peerDiscoveryWithError = falliblePeerDiscovery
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
            return ClusterDNS.resolveIPv6Addresses(host: "fly-local-6pn")?.first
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
            falliblePeerDiscovery: {
                guard let ips = ClusterDNS.resolveIPv6Addresses(host: internalHost) else {
                    return nil
                }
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
    public static let defaultMaxSyncPages = 256
    /// Maximum real-time mutations buffered for serial peer replication. Excess
    /// bursts shed oldest queued pushes cleanly while periodic anti-entropy sync
    /// reconciles the authoritative store state without starving peer sockets.
    public static let maxQueuedReplications = 256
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
    private let maxSyncPages: Int
    private let lock = NSLock()
    /// Dedicated blocking queue for POSIX `getaddrinfo` DNS lookups so they never
    /// starve Swift's cooperative thread pool on single-vCPU VMs.
    private let discoveryQueue = DispatchQueue(label: "chat.bitchat.push-gateway.cluster-dns", qos: .utility)

    private struct DevicesConflictBackoff {
        let localDigest: String
        let remoteDigest: String
    }

    private enum QueuedReplication: Sendable {
        case register(pubkeyHex: String, device: DeviceRegistration)
        case unregister(pubkeyHex: String, token: String, deletedAt: Date)
    }

    private var discoveredPeers: [ClusterPeer]
    private var failureCountsByNodeID: [String: Int] = [:]
    private var dnsMissCountsByNodeID: [String: Int] = [:]
    private var lastSeenSyncAtByNodeID: [String: Date] = [:]
    private var lastFullSeenSyncAtByNodeID: [String: Date] = [:]
    private var unresolvedDeviceConflictsByNodeID: [String: DevicesConflictBackoff] = [:]
    private var activeNodes: [String]
    private var topologyGeneration: UInt64 = 1
    private var cachedCounts: (storeGen: UInt64, topoGen: UInt64, registered: Int, owned: Int)?
    private var roundRobinCursor = 0
    private var syncTimer: DispatchSourceTimer?
    private var suspectProbeWorkItem: DispatchWorkItem?
    private var pendingReplications: [QueuedReplication] = []
    private var pendingReplicationHead = 0
    private var replicationDrainTask: Task<Void, Never>?
    private var isRunning = false
    private var isSyncInProgress = false
    private var isSuspectProbeInProgress = false

    public init(
        config: ClusterConfiguration,
        store: RegistrationStore,
        syncPageLimit: Int = ClusterCoordinator.defaultSyncPageLimit,
        maxSyncPages: Int = ClusterCoordinator.defaultMaxSyncPages,
        sendRequest: PeerRequestSender? = nil,
        onTopologyOrStateChanged: @escaping @Sendable () -> Void = {}
    ) {
        self.config = config
        self.store = store
        self.syncPageLimit = max(1, min(syncPageLimit, RegistrationStore.maxSyncPageLimit))
        self.maxSyncPages = max(1, maxSyncPages)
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

    public var currentTopologyGeneration: UInt64 {
        lock.withLock { topologyGeneration }
    }

    internal func lastSeenSyncAt(forNodeID nodeID: String) -> Date? {
        lock.withLock { lastSeenSyncAtByNodeID[nodeID] }
    }

    public func owns(pubkeyHex: String) -> Bool {
        let nodes = activeNodeIDs
        if nodes.count <= 1 { return true }
        return RendezvousHash.isOwned(pubkeyHex: pubkeyHex, by: config.selfPeer.nodeID, sortedUniqueNodes: nodes)
    }

    public func ownedPubkeys(from pubkeys: [String]) -> [String] {
        let nodes = activeNodeIDs
        if nodes.count <= 1 { return pubkeys }
        let selfID = config.selfPeer.nodeID
        return pubkeys.filter {
            RendezvousHash.isOwned(pubkeyHex: $0, by: selfID, sortedUniqueNodes: nodes)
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
        for pk in pubkeys where RendezvousHash.isOwned(pubkeyHex: pk, by: selfID, sortedUniqueNodes: nodes) {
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
        startInternal(onInitialComplete: nil)
    }

    /// Starts clustering and waits up to `timeoutSeconds` for the initial peer discovery
    /// and boot anti-entropy sync to complete so `RelayWatcher` subscribes only to owned
    /// shards once the ring is populated.
    public func startAndWaitForInitialDiscovery(timeoutSeconds: TimeInterval = 2.0) {
        let sem = DispatchSemaphore(value: 0)
        let startedNow = startInternal {
            sem.signal()
        }
        guard startedNow, timeoutSeconds > 0 else { return }
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            Self.logError("initial cluster discovery/sync exceeded \(String(format: "%.1f", timeoutSeconds))s boot wait; continuing in background")
        }
    }

    @discardableResult
    private func startInternal(onInitialComplete: (@Sendable () -> Void)?) -> Bool {
        let didStart: Bool = lock.withLock {
            guard !isRunning else { return false }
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
            return true
        }

        guard didStart else { return false }

        // Immediately discover peers and pull snapshots on boot so cloned/restarted
        // machines catch up before taking ownership of their pubkey shard.
        Task {
            await self.refreshDiscoveryAndSync(syncAllPeers: true)
            onInitialComplete?()
        }
        return true
    }

    public func stop() {
        let (timer, suspectItem, drainTask): (DispatchSourceTimer?, DispatchWorkItem?, Task<Void, Never>?) = lock.withLock {
            isRunning = false
            let t = syncTimer
            syncTimer = nil
            let s = suspectProbeWorkItem
            suspectProbeWorkItem = nil
            pendingReplications.removeAll(keepingCapacity: false)
            pendingReplicationHead = 0
            let d = replicationDrainTask
            replicationDrainTask = nil
            return (t, s, d)
        }
        timer?.cancel()
        suspectItem?.cancel()
        drainTask?.cancel()
    }

    private func runPeerDiscoveryOffPool() async -> [ClusterPeer]? {
        await withCheckedContinuation { continuation in
            discoveryQueue.async { [config] in
                continuation.resume(returning: config.peerDiscoveryWithError())
            }
        }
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

        let peers = await runPeerDiscoveryOffPool()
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

    /// Number of real-time mutations currently waiting in the bounded replication queue.
    public var pendingReplicationCount: Int {
        lock.withLock {
            max(0, pendingReplications.count - pendingReplicationHead)
        }
    }

    /// Enqueues a registration mutation for bounded, serialized real-time peer fan-out.
    /// Avoids spawning unbounded unstructured `Task`s per incoming HTTP request.
    public func enqueueRegisterReplication(pubkeyHex: String, device: DeviceRegistration) {
        enqueueReplication(.register(pubkeyHex: pubkeyHex, device: device))
    }

    /// Enqueues an unregistration tombstone mutation for bounded, serialized real-time peer fan-out.
    public func enqueueUnregisterReplication(pubkeyHex: String, token: String, deletedAt: Date) {
        enqueueReplication(.unregister(pubkeyHex: pubkeyHex, token: token, deletedAt: deletedAt))
    }

    private func enqueueReplication(_ item: QueuedReplication) {
        lock.withLock {
            let liveCount = pendingReplications.count - pendingReplicationHead
            if liveCount >= Self.maxQueuedReplications {
                pendingReplicationHead += 1
            }
            pendingReplications.append(item)
            if pendingReplicationHead >= 64 && pendingReplicationHead * 2 >= pendingReplications.count {
                pendingReplications.removeFirst(pendingReplicationHead)
                pendingReplicationHead = 0
            }
            if replicationDrainTask == nil {
                replicationDrainTask = Task { [weak self] in
                    await self?.drainReplicationQueue()
                }
            }
        }
    }

    private func drainReplicationQueue() async {
        while !Task.isCancelled {
            let next: QueuedReplication? = lock.withLock {
                guard pendingReplicationHead < pendingReplications.count else {
                    pendingReplications.removeAll(keepingCapacity: false)
                    pendingReplicationHead = 0
                    replicationDrainTask = nil
                    return nil
                }
                let item = pendingReplications[pendingReplicationHead]
                pendingReplicationHead += 1
                if pendingReplicationHead >= 64 && pendingReplicationHead * 2 >= pendingReplications.count {
                    pendingReplications.removeFirst(pendingReplicationHead)
                    pendingReplicationHead = 0
                }
                return item
            }
            guard let next else { return }
            switch next {
            case .register(let pubkeyHex, let device):
                await replicateRegister(pubkeyHex: pubkeyHex, device: device)
            case .unregister(let pubkeyHex, let token, let deletedAt):
                await replicateUnregister(pubkeyHex: pubkeyHex, token: token, deletedAt: deletedAt)
            }
        }
        lock.withLock {
            replicationDrainTask = nil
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
        _ rawPeers: [ClusterPeer]?,
        selectAll: Bool
    ) -> (topologyChanged: Bool, peersToSync: [ClusterPeer]) {
        if rawPeers == nil {
            Self.logError("peer DNS discovery returned an error; retaining existing peer list")
        }
        return lock.withLock {
            var dnsMissingPeersToProbe: [ClusterPeer] = []
            if let rawPeers {
                var freshByID: [String: ClusterPeer] = [config.selfPeer.nodeID: config.selfPeer]
                for peer in rawPeers {
                    freshByID[peer.nodeID] = peer
                }

                // Reset consecutive DNS miss counters for all peers currently present in DNS.
                for nodeID in freshByID.keys {
                    dnsMissCountsByNodeID.removeValue(forKey: nodeID)
                }

                // Retain previously healthy peers until they exceed `maxConsecutiveDNSMisses`
                // (probing them immediately so genuinely dead peers fail over without waiting,
                // while transient single-tick DNS hiccups never cause unnecessary ring churn).
                var mergedByID = freshByID
                for existing in discoveredPeers where existing.nodeID != config.selfPeer.nodeID {
                    guard freshByID[existing.nodeID] == nil else { continue }
                    let misses = (dnsMissCountsByNodeID[existing.nodeID] ?? 0) + 1
                    let failures = failureCountsByNodeID[existing.nodeID] ?? 0
                    if misses < config.maxConsecutiveDNSMisses && failures < config.maxConsecutiveFailures {
                        dnsMissCountsByNodeID[existing.nodeID] = misses
                        mergedByID[existing.nodeID] = existing
                        dnsMissingPeersToProbe.append(existing)
                    } else {
                        dnsMissCountsByNodeID.removeValue(forKey: existing.nodeID)
                    }
                }

                let sortedPeers = mergedByID.values.sorted { $0.nodeID < $1.nodeID }
                discoveredPeers = sortedPeers

                // Drop failure and sync tracking for peers no longer present in merged peer set.
                let knownIDs = Set(mergedByID.keys)
                failureCountsByNodeID = failureCountsByNodeID.filter { knownIDs.contains($0.key) }
                dnsMissCountsByNodeID = dnsMissCountsByNodeID.filter { knownIDs.contains($0.key) }
                lastSeenSyncAtByNodeID = lastSeenSyncAtByNodeID.filter { knownIDs.contains($0.key) }
                lastFullSeenSyncAtByNodeID = lastFullSeenSyncAtByNodeID.filter { knownIDs.contains($0.key) }
                unresolvedDeviceConflictsByNodeID = unresolvedDeviceConflictsByNodeID.filter { knownIDs.contains($0.key) }
            }

            let topologyChanged = recomputeActiveNodesLocked()
            let others = discoveredPeers.filter { $0.nodeID != config.selfPeer.nodeID }
            guard !others.isEmpty else {
                return (topologyChanged, [])
            }

            if selectAll {
                return (topologyChanged, others)
            }

            let idx = roundRobinCursor % others.count
            roundRobinCursor = (roundRobinCursor + 1) % others.count
            // Always also probe any suspect/evicted peer (`failures > 0`) or DNS-missing peer
            // so unreachable peers fail over rapidly and recovered peers rejoin promptly.
            var selected: [ClusterPeer] = [others[idx]]
            for peer in others {
                let hasFailure = (failureCountsByNodeID[peer.nodeID] ?? 0) > 0
                let missingDNS = (dnsMissCountsByNodeID[peer.nodeID] ?? 0) > 0
                if (hasFailure || missingDNS) && !selected.contains(peer) {
                    selected.append(peer)
                }
            }
            for peer in dnsMissingPeersToProbe where !selected.contains(peer) {
                selected.append(peer)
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
            // If this peer was already absent from DNS AND just failed a live probe,
            // evict it immediately rather than waiting for additional DNS miss ticks.
            if (dnsMissCountsByNodeID[peer.nodeID] ?? 0) > 0 {
                discoveredPeers.removeAll { $0.nodeID == peer.nodeID }
                failureCountsByNodeID.removeValue(forKey: peer.nodeID)
                dnsMissCountsByNodeID.removeValue(forKey: peer.nodeID)
                lastSeenSyncAtByNodeID.removeValue(forKey: peer.nodeID)
                lastFullSeenSyncAtByNodeID.removeValue(forKey: peer.nodeID)
                unresolvedDeviceConflictsByNodeID.removeValue(forKey: peer.nodeID)
                return
            }

            let failures = (failureCountsByNodeID[peer.nodeID] ?? 0) + 1
            failureCountsByNodeID[peer.nodeID] = failures
            if failures >= config.maxConsecutiveFailures {
                // Force a full anti-entropy sweep once an evicted peer recovers.
                lastSeenSyncAtByNodeID.removeValue(forKey: peer.nodeID)
                lastFullSeenSyncAtByNodeID.removeValue(forKey: peer.nodeID)
                unresolvedDeviceConflictsByNodeID.removeValue(forKey: peer.nodeID)
            } else if isRunning {
                // Peer is suspect (0 < failures < maxConsecutiveFailures): schedule a fast probe
                // so genuine outages fail over in seconds rather than waiting multiple sync intervals.
                scheduleSuspectProbeLocked()
            }
        }
    }

    private func scheduleSuspectProbeLocked() {
        guard isRunning, suspectProbeWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.suspectProbeWorkItem = nil
            }
            Task {
                await self.probeSuspectPeers()
            }
        }
        suspectProbeWorkItem = workItem
        let delayMs = max(20, Int((config.suspectProbeIntervalSeconds * 1000).rounded()))
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(delayMs),
            execute: workItem
        )
    }

    private func probeSuspectPeers() async {
        let suspects: [ClusterPeer] = lock.withLock {
            guard isRunning, !isSuspectProbeInProgress else { return [] }
            let list = discoveredPeers.filter { peer in
                guard peer.nodeID != config.selfPeer.nodeID else { return false }
                let failures = failureCountsByNodeID[peer.nodeID] ?? 0
                return failures > 0 && failures < config.maxConsecutiveFailures
            }
            guard !list.isEmpty else { return [] }
            isSuspectProbeInProgress = true
            return list
        }
        guard !suspects.isEmpty else { return }
        defer {
            lock.withLock { isSuspectProbeInProgress = false }
        }

        let probePayload = ClusterSyncRequest(
            paginated: true,
            pushSnapshot: nil,
            pull: false,
            cursor: nil,
            limit: syncPageLimit
        )
        guard let probeBody = try? JSONEncoder().encode(probePayload) else { return }

        for peer in suspects {
            guard lock.withLock({ isRunning }) else { break }
            guard let probeReq = makeInternalRequest(path: "/internal/sync", body: probeBody, to: peer) else {
                continue
            }
            do {
                let (_, status) = try await sendRequest(probeReq)
                if (200..<300).contains(status) {
                    recordSuccess(for: peer)
                } else {
                    Self.logError("suspect peer probe to \(peer.nodeID) failed with HTTP \(status)")
                    recordFailure(for: peer)
                }
            } catch {
                Self.logError("suspect peer probe to \(peer.nodeID) failed: \(Self.scrubbedErrorSummary(error))")
                recordFailure(for: peer)
            }
        }

        let topologyChanged = recomputeActiveNodes()
        if topologyChanged {
            onTopologyOrStateChanged()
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
            } else if status == 408 || status == 429 || (500...599).contains(status) {
                Self.logError("cluster mutation \(path) to \(peer.nodeID) failed with HTTP \(status)")
                recordFailure(for: peer)
            } else {
                // HTTP 400 (and other non-timeout 4xx payload errors) indicate a rejected payload,
                // not a dead peer; never evict a healthy peer or cause split-brain on HTTP 400.
                Self.logError("cluster mutation \(path) to \(peer.nodeID) rejected with HTTP \(status)")
            }
        } catch {
            Self.logError("cluster mutation \(path) to \(peer.nodeID) transport error: \(Self.scrubbedErrorSummary(error))")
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
                Self.logError("cluster sync probe to \(peer.nodeID) failed (HTTP \(status))")
                recordFailure(for: peer)
                return false
            }
            remoteDigests = decoded.digests
        } catch {
            Self.logError("cluster sync probe to \(peer.nodeID) transport error: \(Self.scrubbedErrorSummary(error))")
            recordFailure(for: peer)
            return false
        }

        let syncDevices: Bool
        let syncTombstones: Bool
        let syncSeenEvents: Bool
        if let remoteDigests {
            let localDigests = store.syncDigests(now: syncNow)
            var devicesDiffer = remoteDigests.devices != localDigests.devices
            if !devicesDiffer {
                _ = lock.withLock { unresolvedDeviceConflictsByNodeID.removeValue(forKey: peer.nodeID) }
            } else {
                let suppressedByConflict: Bool = lock.withLock {
                    guard let conflict = unresolvedDeviceConflictsByNodeID[peer.nodeID] else {
                        return false
                    }
                    if conflict.localDigest == localDigests.devices
                        && conflict.remoteDigest == remoteDigests.devices {
                        return true
                    }
                    unresolvedDeviceConflictsByNodeID.removeValue(forKey: peer.nodeID)
                    return false
                }
                if suppressedByConflict {
                    devicesDiffer = false
                }
            }
            syncDevices = devicesDiffer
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

        // Stream push pages one at a time (single JSON encode per page, peak 1 page in RAM).
        var paginator = store.makePushSyncPaginator(
            includeDevices: syncDevices,
            includeTombstones: syncTombstones,
            includeSeenEvents: syncSeenEvents,
            seenSince: seenSince,
            limit: syncPageLimit,
            now: syncNow
        )
        guard let initialBody = paginator.nextEncodedRequest(),
              let initialReq = makeInternalRequest(path: "/internal/sync", body: initialBody, to: peer) else {
            return false
        }

        var mergedAnyChange = false
        var sawDeviceCapacityRejection = false

        // 1. Exchange local page 0 and pull remote page 0 in a single round-trip.
        let firstResponse: ClusterSyncResponse
        do {
            let (data, status) = try await sendRequest(initialReq)
            guard (200..<300).contains(status),
                  let decoded = try? decoder.decode(ClusterSyncResponse.self, from: data) else {
                Self.logError("cluster sync initial exchange with \(peer.nodeID) failed (HTTP \(status))")
                recordFailure(for: peer)
                return false
            }
            firstResponse = decoded
            if firstResponse.devicesCapacityRejected == true {
                sawDeviceCapacityRejection = true
            }
            let firstMerge = store.mergeDetailed(snapshot: firstResponse.asSnapshot, now: syncNow)
            if firstMerge.pubkeySetChanged {
                mergedAnyChange = true
            }
            if firstMerge.capacityRejected {
                sawDeviceCapacityRejection = true
            }
        } catch {
            Self.logError("cluster sync initial exchange with \(peer.nodeID) error: \(Self.scrubbedErrorSummary(error))")
            recordFailure(for: peer)
            return false
        }

        // 2. Stream any remaining local snapshot pages (`pull: false` keeps responses tiny).
        while let pushBody = paginator.nextEncodedRequest() {
            guard let pushReq = makeInternalRequest(path: "/internal/sync", body: pushBody, to: peer) else {
                recordFailure(for: peer)
                return mergedAnyChange
            }
            do {
                let (ackData, status) = try await sendRequest(pushReq)
                guard (200..<300).contains(status) else {
                    Self.logError("cluster sync push page to \(peer.nodeID) failed (HTTP \(status))")
                    recordFailure(for: peer)
                    return mergedAnyChange
                }
                if !ackData.isEmpty,
                   let ackResp = try? decoder.decode(ClusterSyncResponse.self, from: ackData),
                   ackResp.devicesCapacityRejected == true {
                    sawDeviceCapacityRejection = true
                }
            } catch {
                Self.logError("cluster sync push page to \(peer.nodeID) error: \(Self.scrubbedErrorSummary(error))")
                recordFailure(for: peer)
                return mergedAnyChange
            }
        }

        // 3. Pull any remaining remote snapshot pages until `nextCursor == nil`.
        let reqIncludeDevices: Bool? = syncDevices ? nil : false
        let reqIncludeTombstones: Bool? = syncTombstones ? nil : false
        let reqIncludeSeenEvents: Bool? = syncSeenEvents ? nil : false
        var cursor = firstResponse.nextCursor
        var pullCount = 1
        var pullTruncated = false
        while let activeCursor = cursor {
            if pullCount >= maxSyncPages {
                pullTruncated = true
                Self.logError("cluster sync pull from \(peer.nodeID) truncated after \(maxSyncPages) pages; skipping sync watermark update")
                break
            }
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
                    Self.logError("cluster sync pull page from \(peer.nodeID) failed (HTTP \(status))")
                    recordFailure(for: peer)
                    return mergedAnyChange
                }
                let pageMerge = store.mergeDetailed(snapshot: pageResp.asSnapshot, now: syncNow)
                if pageMerge.pubkeySetChanged {
                    mergedAnyChange = true
                }
                if pageMerge.capacityRejected {
                    sawDeviceCapacityRejection = true
                }
                if pageResp.nextCursor == activeCursor {
                    pullTruncated = true
                    Self.logError("cluster sync pull from \(peer.nodeID) returned non-advancing cursor; skipping sync watermark update")
                    break
                }
                cursor = pageResp.nextCursor
                pullCount += 1
            } catch {
                Self.logError("cluster sync pull page from \(peer.nodeID) error: \(Self.scrubbedErrorSummary(error))")
                recordFailure(for: peer)
                return mergedAnyChange
            }
        }

        if !pullTruncated {
            if syncDevices, let remoteDigests {
                if sawDeviceCapacityRejection {
                    let postLocalDevices = store.syncDigests(now: syncNow).devices
                    let latestRemoteDevices = firstResponse.digests?.devices ?? remoteDigests.devices
                    if postLocalDevices != latestRemoteDevices {
                        lock.withLock {
                            unresolvedDeviceConflictsByNodeID[peer.nodeID] = DevicesConflictBackoff(
                                localDigest: postLocalDevices,
                                remoteDigest: latestRemoteDevices
                            )
                        }
                    } else {
                        _ = lock.withLock { unresolvedDeviceConflictsByNodeID.removeValue(forKey: peer.nodeID) }
                    }
                } else {
                    _ = lock.withLock { unresolvedDeviceConflictsByNodeID.removeValue(forKey: peer.nodeID) }
                }
            }
            recordSyncSuccess(for: peer, at: syncNow, syncedFullSeen: !syncSeenEvents || seenSince == nil)
        }
        return mergedAnyChange
    }

    private static func logError(_ message: String) {
        PushGatewayIO.writeStderr("ClusterCoordinator warning: \(message)")
    }

    private static func scrubbedErrorSummary(_ error: Error) -> String {
        let nsErr = error as NSError
        return "\(nsErr.domain)(\(nsErr.code))"
    }
}
