//
// main.swift
// bitchat-push-gateway
//
// Entry point for the BitChat zero-knowledge APNs push gateway.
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

signal(SIGPIPE, SIG_IGN)
#if os(Linux)
setbuf(stdout, nil)
setbuf(stderr, nil)
#endif

let env = ProcessInfo.processInfo.environment

func fail(_ message: String) -> Never {
    fputs("error: \(message)\n", stderr)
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
          let data = Data(base64Encoded: b64),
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
let relays = (env["NOSTR_RELAYS"]?
    .split(separator: ",")
    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    .filter { $0.hasPrefix("wss://") }) ?? RelayWatcher.defaultRelays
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

// Optional Fly.io 6PN (or static peer) multi-region clustering
let clusterSyncInterval = TimeInterval(max(2, Int(env["CLUSTER_SYNC_INTERVAL_SECONDS"] ?? "15") ?? 15))
let rawClusterPeers = env["CLUSTER_PEERS"]?.trimmingCharacters(in: .whitespacesAndNewlines)
let rawFlyApp = env["FLY_APP_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
let clusterConfigured = ClusterConfiguration.isClusteringIntended(environment: env)
let requireExplicitClusterSecret: Bool = {
    let raw = env["REQUIRE_EXPLICIT_CLUSTER_SECRET"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return raw == "1" || raw == "true" || raw == "yes"
}()

let (clusterAuthToken, usingFallbackClusterSecret): (String?, Bool) = {
    guard clusterConfigured else { return (nil, false) }
    switch ClusterAuth.resolveClusterSecret(
        explicitSecret: env["CLUSTER_SECRET"],
        privateKeyPEM: pem,
        requireExplicit: requireExplicitClusterSecret
    ) {
    case .explicit(let token):
        return (token, false)
    case .derivedFallback(let token, let warning):
        fputs("WARNING: \(warning)\n", stderr)
        return (token, true)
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
        return ClusterConfiguration.fly6PN(
            appName: flyApp,
            port: internalPort ?? port,
            authToken: authToken,
            privateIPOverride: env["FLY_PRIVATE_IP"],
            syncIntervalSeconds: clusterSyncInterval
        )
    }
    return nil
}()

if clusterConfigured && clusterConfig == nil {
    fputs(
        "WARNING: clustering is configured (FLY_APP_NAME/CLUSTER_PEERS) but runtime 6PN discovery failed at startup; retaining hashed deletion tombstones and shared digest keys until cluster connectivity recovers.\n",
        stderr
    )
}

// Derive keyed HMAC secrets for opaque tombstones and per-device delivery dedup keys.
// Prefer dedicated STORE_DIGEST_KEY (with optional STORE_DIGEST_KEY_PREVIOUS for zero-downtime
// rotation), persist a local 0600 `.digest-key` in standalone mode, and retain multi-key
// fallbacks so adding CLUSTER_SECRET or rotating keys preserves existing digests.
// Use `clusterConfigured` (configured intent) rather than `clusterConfig != nil` so a transient
// 6PN startup failure on a clustered deploy never drops deletion fences or creates a node-local key.
let dataURL = URL(fileURLWithPath: dataPath)
let storeDigestKeys = RegistrationStore.resolveDigestKeys(
    explicitDigestKey: env["STORE_DIGEST_KEY"],
    previousDigestKey: env["STORE_DIGEST_KEY_PREVIOUS"],
    clusterAuthToken: clusterAuthToken,
    privateKeyPEM: pem,
    clusterEnabled: clusterConfigured,
    stateDirectoryURL: dataURL.deletingLastPathComponent()
)
for warning in storeDigestKeys.warnings {
    fputs("WARNING: \(warning)\n", stderr)
}
let store = RegistrationStore(
    persistenceURL: dataURL,
    registrationTTL: registrationTTL,
    recordTombstones: clusterConfigured,
    digestKey: storeDigestKeys.primary,
    fallbackDigestKeys: storeDigestKeys.fallbacks,
    dualWriteFallbackKeys: storeDigestKeys.dualWriteFallbacks
)

final class WatcherBox: @unchecked Sendable {
    var watcher: RelayWatcher?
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

let watcher = RelayWatcher(
    relayURLs: relays,
    store: store,
    apns: apns,
    ownedPubkeysFilter: ownedPubkeysFilter,
    onTokenInvalidated: onTokenInvalidated
)
watcherBox.watcher = watcher

let activeClusterToken: String? = cluster != nil ? clusterAuthToken : nil
let trustFlyClientIP = PushGatewayRouter.defaultTrustFlyClientIP(environment: env)
let publicRouter = PushGatewayRouter(
    store: store,
    apns: apns,
    allowedOrigins: configuredOrigins,
    relayCountProvider: { watcher.relayCount },
    onSubscriptionsChanged: { watcher.refreshSubscriptionsIfNeeded() },
    clusterAuthToken: internalPort == nil ? activeClusterToken : nil,
    clusterPeerCountProvider: { cluster?.peerCount ?? 1 },
    pubkeyCountsProvider: pubkeyCountsProvider,
    region: region,
    routeScope: internalPort == nil ? .all : .publicOnly,
    trustFlyClientIP: trustFlyClientIP,
    onRegisterReplicated: onRegisterReplicated,
    onUnregisterReplicated: onUnregisterReplicated
)

let internalServer: POSIXHTTPServer? = (cluster != nil ? internalPort : nil).map { iPort in
    let internalRouter = PushGatewayRouter(
        store: store,
        apns: apns,
        allowedOrigins: configuredOrigins,
        relayCountProvider: { watcher.relayCount },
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
    return POSIXHTTPServer(port: iPort, router: internalRouter, bindHost: internalBindHost)
}

let server = POSIXHTTPServer(port: port, router: publicRouter)

// Install SIGINT/SIGTERM handlers to flush debounced RegistrationStore writes cleanly on shutdown.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let shutdownQueue = DispatchQueue(label: "chat.bitchat.push-gateway.shutdown")
let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: shutdownQueue)
let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: shutdownQueue)
let performGracefulShutdown: @Sendable () -> Void = {
    watcher.stop()
    cluster?.stop()
    internalServer?.stop()
    server.stop()
    store.flush()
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
        fail("Internal HTTP server failed on :\(internalPort): \(error.localizedDescription)")
    }
}

cluster?.start()
watcher.start()
print("bitchat-push-gateway listening on :\(port)")
if internalServer != nil, let internalPort {
    let hostLabel = (internalBindHost?.isEmpty == false ? internalBindHost! : "*")
    print("  Internal    : \(hostLabel):\(internalPort)")
}
print("  APNs Key ID : \(resolvedKeyID)")
print("  Team ID     : \(teamID)")
print("  Bundle ID   : \(bundleID)")
print("  Relays      : \(relays.joined(separator: ", "))")
print("  TTL         : \(ttlDays) day(s)")
let rotationNote = storeDigestKeys.dualWriteFallbacks.isEmpty
    ? ""
    : ", dual-writing \(storeDigestKeys.dualWriteFallbacks.count) rotation key(s)"
print("  Digest key  : \(storeDigestKeys.sourceDescription) (\(storeDigestKeys.fallbacks.count) read fallback(s)\(rotationNote))")
print("  Registered  : \(store.pubkeyCount) pubkey(s)")
if let region, !region.isEmpty {
    print("  Region      : \(region)")
}
if let cluster {
    let authLabel = usingFallbackClusterSecret
        ? "WARNING: .p8-derived fallback (set CLUSTER_SECRET + REQUIRE_EXPLICIT_CLUSTER_SECRET=1)"
        : "explicit CLUSTER_SECRET"
    print("  Cluster     : enabled (node=\(cluster.selfNodeID), sync=\(Int(clusterSyncInterval))s, auth=\(authLabel))")
}

do {
    try server.startBlocking()
} catch {
    store.flush()
    fail("HTTP server failed: \(error.localizedDescription)")
}
