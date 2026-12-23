//
// main.swift
// bitchat-push-gateway
//
// Entry point for the BitChat content-blind APNs push gateway.
//
// Usage:
//   APNS_KEY_PATH=~/Downloads/AuthKey_XXXXXXXXXX.p8 \
//   APNS_TEAM_ID=L3N5LHJD5Y \
//   APNS_BUNDLE_ID=chat.bitchat \
//   swift run --package-path push-gateway
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import PushGatewayCore
import Synchronization

signal(SIGPIPE, SIG_IGN)

let env = ProcessInfo.processInfo.environment

func fail(_ message: String) -> Never {
    PushGatewayIO.writeStderr("error: \(message)")
    exit(1)
}

// 1. Load .p8 private key PEM from APNS_KEY_PATH or APNS_KEY_BASE64
let pem: String
var inferredKeyID: String?
if let rawPath = env["APNS_KEY_PATH"], !rawPath.isEmpty {
    let expandedPath = NSString(string: rawPath).expandingTildeInPath
    guard let contents = try? String(contentsOfFile: expandedPath, encoding: .utf8) else {
        fail("Could not read APNS_KEY_PATH at \(expandedPath)")
    }
    pem = contents
    inferredKeyID = APNSConfiguration.inferKeyID(fromPath: expandedPath)
} else if let b64 = env["APNS_KEY_BASE64"],
          let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
          let decoded = String(data: data, encoding: .utf8) {
    pem = decoded
} else {
    fail("Set APNS_KEY_PATH=/path/to/AuthKey_XXXXXXXXXX.p8 or APNS_KEY_BASE64")
}

let resolvedKeyID: String
if let explicitKeyID = env["APNS_KEY_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitKeyID.isEmpty {
    resolvedKeyID = explicitKeyID
} else if let inferredKeyID {
    resolvedKeyID = inferredKeyID
} else {
    fail("Set APNS_KEY_ID (10-char Apple APNs Key ID) or name the file AuthKey_<KEYID>.p8")
}

let teamID = env["APNS_TEAM_ID"] ?? "L3N5LHJD5Y"
let bundleID = env["APNS_BUNDLE_ID"] ?? "chat.bitchat"
let port = UInt16(env["PORT"] ?? "8787") ?? 8787
let internalPort: UInt16? = {
    guard let raw = env["INTERNAL_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty else {
        return nil
    }
    guard let parsed = UInt16(raw), parsed > 0 else {
        fail("Invalid INTERNAL_PORT '\(raw)': must be a valid TCP port (1-65535).")
    }
    return parsed == port ? nil : parsed
}()
let internalBindHost = env["INTERNAL_BIND_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines)
let dataPath = env["PUSH_DATA_PATH"] ?? "./data/registrations.json"
let ttlDays = max(1, Int(env["PUSH_TTL_DAYS"] ?? "30") ?? 30)
let registrationTTL = TimeInterval(ttlDays) * 24 * 60 * 60
let region = env["FLY_REGION"]?.trimmingCharacters(in: .whitespacesAndNewlines)
let relays: [String] = {
    let parsed = env["NOSTR_RELAYS"]?
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { $0.hasPrefix("wss://") } ?? []
    return parsed.isEmpty ? RelayWatcher.defaultRelays : parsed
}()
let configuredOrigins: Set<String> = {
    let raw = env["PUBLIC_ORIGINS"] ?? env["PUBLIC_ORIGIN"] ?? ""
    var origins = Set(
        raw.split(separator: ",")
            .compactMap { NIP98Verifier.normalizedOrigin(from: String($0)) }
    )
    if origins.isEmpty, let flyApp = env["FLY_APP_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !flyApp.isEmpty {
        if let origin = NIP98Verifier.normalizedOrigin(from: "https://\(flyApp).fly.dev") {
            origins.insert(origin)
        }
    }
    return origins
}()

let config = APNSConfiguration(
    keyID: resolvedKeyID,
    teamID: teamID,
    defaultBundleID: bundleID,
    privateKeyPEM: pem
)

let apns: APNSClient
do {
    apns = try APNSClient(config: config)
    _ = try apns.providerJWT() // Validate .p8 signing immediately at startup
} catch {
    fail("APNs init failed: \(error.localizedDescription)")
}

let store = RegistrationStore(
    persistenceURL: URL(fileURLWithPath: dataPath),
    registrationTTL: registrationTTL
)

// Optional Fly.io 6PN (or static peer) multi-region clustering
let clusterEnabled = env["CLUSTER_ENABLED"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "false"
let clusterSyncInterval = TimeInterval(max(2, Int(env["CLUSTER_SYNC_INTERVAL_SECONDS"] ?? "15") ?? 15))
let rawClusterPeers = env["CLUSTER_PEERS"]?.trimmingCharacters(in: .whitespacesAndNewlines)
let rawFlyApp = env["FLY_APP_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
let clusterConfigured = clusterEnabled && ((rawClusterPeers?.isEmpty == false) || (rawFlyApp?.isEmpty == false))
let requireExplicitClusterSecret: Bool = {
    let raw = env["REQUIRE_EXPLICIT_CLUSTER_SECRET"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return raw == "1" || raw == "true" || raw == "yes"
}()

let clusterAuthToken: String? = {
    guard clusterConfigured else { return nil }
    switch ClusterAuth.resolveClusterSecret(
        explicitSecret: env["CLUSTER_SECRET"],
        privateKeyPEM: pem,
        requireExplicit: requireExplicitClusterSecret
    ) {
    case .explicit(let token):
        return token
    case .derivedFallback(let token, let warning):
        PushGatewayIO.writeStderr("WARNING: \(warning)")
        return token
    case .missingRequired:
        fail("CLUSTER_SECRET must be set when REQUIRE_EXPLICIT_CLUSTER_SECRET=1 and clustering is enabled.")
    }
}()

let clusterConfig: ClusterConfiguration? = {
    guard clusterConfigured, let authToken = clusterAuthToken else { return nil }
    if let rawPeers = rawClusterPeers, !rawPeers.isEmpty {
        guard let rawSelf = env["CLUSTER_SELF_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSelf.isEmpty,
              let selfURL = URL(string: rawSelf) else {
            fail("CLUSTER_SELF_URL must be set to a valid URL when CLUSTER_PEERS is configured.")
        }
        guard ClusterConfiguration.isAllowedStaticPeerURL(selfURL) else {
            fail("Insecure CLUSTER_SELF_URL '\(rawSelf)': non-6PN / non-loopback cluster URLs must use https://.")
        }
        let peerTokens = rawPeers
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var peerURLs: [URL] = []
        for token in peerTokens {
            guard let url = URL(string: token) else {
                fail("Invalid URL in CLUSTER_PEERS: '\(token)'.")
            }
            guard ClusterConfiguration.isAllowedStaticPeerURL(url) else {
                fail("Insecure CLUSTER_PEERS URL '\(token)': non-6PN / non-loopback static peers must use https://.")
            }
            peerURLs.append(url)
        }
        guard let cfg = ClusterConfiguration.staticPeers(
            selfURL: selfURL,
            peerURLs: peerURLs,
            authToken: authToken,
            syncIntervalSeconds: clusterSyncInterval
        ) else {
            fail("Failed to initialize static cluster configuration.")
        }
        return cfg
    }
    if let flyApp = rawFlyApp, !flyApp.isEmpty {
        let cfg = ClusterConfiguration.fly6PN(
            appName: flyApp,
            port: internalPort ?? port,
            authToken: authToken,
            privateIPOverride: env["FLY_PRIVATE_IP"],
            syncIntervalSeconds: clusterSyncInterval
        )
        if cfg == nil {
            PushGatewayIO.writeStderr("WARNING: FLY_APP_NAME is set ('\(flyApp)'), but Fly 6PN cluster initialization failed (could not resolve fly-local-6pn or FLY_PRIVATE_IP). Running standalone without peer replication!")
        }
        return cfg
    }
    return nil
}()

final class WatcherBox: Sendable {
    private let storage = Mutex<RelayWatcher?>(nil)

    var watcher: RelayWatcher? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}
let watcherBox = WatcherBox()

let cluster: ClusterCoordinator? = clusterConfig.map { cfg in
    ClusterCoordinator(
        config: cfg,
        store: store,
        onTopologyOrStateChanged: {
            watcherBox.watcher?.refreshSubscriptionsIfNeeded()
        }
    )
}

let ownedPubkeysFilter: (@Sendable ([String]) -> [String])? = cluster.map { coord in
    { @Sendable pubkeys in coord.ownedPubkeys(from: pubkeys) }
}
let topologyGenerationProvider: (@Sendable () -> UInt64)? = cluster.map { coord in
    { @Sendable in coord.currentTopologyGeneration }
}
let onTokenInvalidated: (@Sendable (String, String, Date) -> Void)? = cluster.map { coord in
    { @Sendable pubkey, token, deletedAt in
        Task {
            await coord.replicateUnregister(pubkeyHex: pubkey, token: token, deletedAt: deletedAt)
        }
    }
}
let pubkeyCountsProvider: (@Sendable () -> (registered: Int, owned: Int))? = cluster.map { coord in
    { @Sendable in coord.pubkeyCounts() }
}
let onRegisterReplicated: (@Sendable (String, DeviceRegistration) -> Void)? = cluster.map { coord in
    { @Sendable pubkey, device in
        Task {
            await coord.replicateRegister(pubkeyHex: pubkey, device: device)
        }
    }
}
let onUnregisterReplicated: (@Sendable (String, String, Date) -> Void)? = cluster.map { coord in
    { @Sendable pubkey, token, deletedAt in
        Task {
            await coord.replicateUnregister(pubkeyHex: pubkey, token: token, deletedAt: deletedAt)
        }
    }
}

let maxPubkeysPerSub = env["RELAY_MAX_PUBKEYS_PER_SUB"]
    .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    .map { max(1, min(RelayWatcher.maxAdaptivePubkeysPerSubscription, $0)) }
    ?? RelayWatcher.defaultMaxPubkeysPerSubscription
let newPubkeyPerIPPerHour = env["REGISTER_MAX_NEW_PER_IP_PER_HOUR"]
    .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    .map { max(1, $0) }
    ?? PushGatewayRouter.defaultNewPubkeyPerIPRatePerHour
let newPubkeyGlobalPerHour = env["REGISTER_MAX_NEW_PER_HOUR"]
    .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    .map { max(1, $0) }
    ?? PushGatewayRouter.defaultNewPubkeyGlobalRatePerHour
let minRegisterPoWBits = env["REGISTER_MIN_POW_BITS"]
    .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    .map { max(0, min(32, $0)) }
    ?? 0

let watcher = RelayWatcher(
    relayURLs: relays,
    store: store,
    apns: apns,
    ownedPubkeysFilter: ownedPubkeysFilter,
    topologyGenerationProvider: topologyGenerationProvider,
    onTokenInvalidated: onTokenInvalidated,
    maxPubkeysPerSubscription: maxPubkeysPerSub,
    incrementalChunkRefresh: true,
    subscriptionRefreshDebounceSeconds: 0.5
)
watcherBox.watcher = watcher

let activeClusterToken: String? = cluster != nil ? clusterAuthToken : nil
let trustFlyClientIP = PushGatewayRouter.defaultTrustFlyClientIP(environment: env)
let publicRouter = PushGatewayRouter(
    store: store,
    apns: apns,
    allowedOrigins: configuredOrigins,
    relayCountProvider: { watcher.relayCount },
    connectedRelayCountProvider: { watcher.connectedRelayCount },
    onSubscriptionsChanged: { watcher.refreshSubscriptionsIfNeeded() },
    clusterAuthToken: internalPort == nil ? activeClusterToken : nil,
    clusterPeerCountProvider: { cluster?.peerCount ?? 1 },
    pubkeyCountsProvider: pubkeyCountsProvider,
    region: region,
    routeScope: internalPort == nil ? .all : .publicOnly,
    trustFlyClientIP: trustFlyClientIP,
    newPubkeyPerIPRatePerHour: newPubkeyPerIPPerHour,
    newPubkeyGlobalRatePerHour: newPubkeyGlobalPerHour,
    minRegisterPoWBits: minRegisterPoWBits,
    onRegisterReplicated: onRegisterReplicated,
    onUnregisterReplicated: onUnregisterReplicated
)

let internalRouter: PushGatewayRouter? = internalPort.map { _ in
    PushGatewayRouter(
        store: store,
        apns: apns,
        allowedOrigins: configuredOrigins,
        relayCountProvider: { watcher.relayCount },
        connectedRelayCountProvider: { watcher.connectedRelayCount },
        onSubscriptionsChanged: { watcher.refreshSubscriptionsIfNeeded() },
        clusterAuthToken: activeClusterToken,
        clusterPeerCountProvider: { cluster?.peerCount ?? 1 },
        pubkeyCountsProvider: pubkeyCountsProvider,
        region: region,
        routeScope: .internalOnly,
        trustFlyClientIP: false,
        onRegisterReplicated: onRegisterReplicated,
        onUnregisterReplicated: onUnregisterReplicated
    )
}

#if os(Linux)
let internalServer: NIOHTTPServer? = internalPort.flatMap { iPort in
    internalRouter.map { iRouter in
        NIOHTTPServer(
            port: iPort,
            router: iRouter,
            bindHost: internalBindHost
        )
    }
}

let server = NIOHTTPServer(
    port: port,
    router: publicRouter
)
#else
let internalServer: POSIXHTTPServer? = internalPort.flatMap { iPort in
    internalRouter.map { iRouter in
        POSIXHTTPServer(
            port: iPort,
            router: iRouter,
            bindHost: internalBindHost,
            maxConnectionsPerIP: 2,
            maxConcurrentReads: 8,
            maxConcurrentWrites: 4
        )
    }
}

let server = POSIXHTTPServer(
    port: port,
    router: publicRouter,
    maxConnectionsPerIP: 4,
    maxConcurrentReads: 16,
    maxConcurrentWrites: 8
)
#endif

// Synchronize SIGINT/SIGTERM and normal return paths so `store.flush()` ALWAYS completes
// before the process exits (preventing `server.stop()` from unblocking `startBlocking()`
// and terminating `main` mid-flush).
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let shutdownCoordinator = GracefulShutdownCoordinator {
    watcher.stop()
    cluster?.stop()
    internalServer?.stop()
    server.stop()
    store.flush()
}
let shutdownQueue = DispatchQueue(label: "chat.bitchat.push-gateway.shutdown")
let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: shutdownQueue)
let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: shutdownQueue)
let performGracefulShutdown: @Sendable () -> Void = {
    shutdownCoordinator.runOnceAndWait()
    exit(0)
}
sigIntSource.setEventHandler(handler: performGracefulShutdown)
sigTermSource.setEventHandler(handler: performGracefulShutdown)
sigIntSource.resume()
sigTermSource.resume()

if let internalServer, let internalPort {
    do {
        try internalServer.startInBackground()
    } catch {
        shutdownCoordinator.runOnceAndWait()
        fail("Internal HTTP server failed on :\(internalPort): \(error.localizedDescription)")
    }
}

// Wait briefly (bounded at 2s) for initial 6PN discovery/sync before starting RelayWatcher
// so cloned/restarted machines subscribe only to their Rendezvous shard.
cluster?.startAndWaitForInitialDiscovery(timeoutSeconds: 2.0)
watcher.start()
PushGatewayIO.writeStdout("bitchat-push-gateway listening on :\(port)")
if let internalPort {
    let hostLabel = (internalBindHost?.isEmpty == false ? internalBindHost! : "*")
    PushGatewayIO.writeStdout("  Internal    : \(hostLabel):\(internalPort)")
}
PushGatewayIO.writeStdout("  APNs Key ID : \(resolvedKeyID)")
PushGatewayIO.writeStdout("  Team ID     : \(teamID)")
PushGatewayIO.writeStdout("  Bundle ID   : \(bundleID)")
PushGatewayIO.writeStdout("  Relays      : \(relays.joined(separator: ", "))")
PushGatewayIO.writeStdout("  TTL         : \(ttlDays) day(s)")
PushGatewayIO.writeStdout("  Registered  : \(store.pubkeyCount) pubkey(s)")
if let region, !region.isEmpty {
    PushGatewayIO.writeStdout("  Region      : \(region)")
}
if let cluster {
    PushGatewayIO.writeStdout("  Cluster     : enabled (node=\(cluster.selfNodeID), sync=\(Int(clusterSyncInterval))s)")
}

do {
    try server.startBlocking()
    shutdownCoordinator.runOnceAndWait()
} catch {
    shutdownCoordinator.runOnceAndWait()
    fail("HTTP server failed: \(error.localizedDescription)")
}
