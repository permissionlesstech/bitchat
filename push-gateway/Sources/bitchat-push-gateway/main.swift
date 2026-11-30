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

let store = RegistrationStore(
    persistenceURL: URL(fileURLWithPath: dataPath),
    registrationTTL: registrationTTL
)

// Optional Fly.io 6PN (or static peer) multi-region clustering
let clusterEnabled = env["CLUSTER_ENABLED"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "false"
let clusterSyncInterval = TimeInterval(max(2, Int(env["CLUSTER_SYNC_INTERVAL_SECONDS"] ?? "15") ?? 15))
let clusterAuthToken: String = {
    if let explicit = env["CLUSTER_SECRET"]?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
        return explicit
    }
    return ClusterAuth.deriveToken(fromPrivateKeyPEM: pem)
}()

let clusterConfig: ClusterConfiguration? = {
    guard clusterEnabled else { return nil }
    if let rawSelf = env["CLUSTER_SELF_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       let selfURL = URL(string: rawSelf),
       let rawPeers = env["CLUSTER_PEERS"] {
        let peerURLs = rawPeers
            .split(separator: ",")
            .compactMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return ClusterConfiguration.staticPeers(
            selfURL: selfURL,
            peerURLs: peerURLs,
            authToken: clusterAuthToken,
            syncIntervalSeconds: clusterSyncInterval
        )
    }
    if let flyApp = env["FLY_APP_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !flyApp.isEmpty {
        return ClusterConfiguration.fly6PN(
            appName: flyApp,
            port: port,
            authToken: clusterAuthToken,
            privateIPOverride: env["FLY_PRIVATE_IP"],
            syncIntervalSeconds: clusterSyncInterval
        )
    }
    return nil
}()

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
let ownedPubkeyCountProvider: (@Sendable () -> Int)? = cluster.map { coord in
    { @Sendable in coord.ownedPubkeys(from: store.allRegisteredPubkeys).count }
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

let router = PushGatewayRouter(
    store: store,
    apns: apns,
    allowedOrigins: configuredOrigins,
    relayCountProvider: { watcher.relayCount },
    onSubscriptionsChanged: { watcher.refreshSubscriptionsIfNeeded() },
    clusterAuthToken: cluster != nil ? clusterAuthToken : nil,
    clusterPeerCountProvider: { cluster?.peerCount ?? 1 },
    ownedPubkeyCountProvider: ownedPubkeyCountProvider,
    region: region,
    onRegisterReplicated: onRegisterReplicated,
    onUnregisterReplicated: onUnregisterReplicated
)

cluster?.start()
watcher.start()
print("bitchat-push-gateway listening on :\(port)")
print("  APNs Key ID : \(resolvedKeyID)")
print("  Team ID     : \(teamID)")
print("  Bundle ID   : \(bundleID)")
print("  Relays      : \(relays.joined(separator: ", "))")
print("  TTL         : \(ttlDays) day(s)")
print("  Registered  : \(store.pubkeyCount) pubkey(s)")
if let region, !region.isEmpty {
    print("  Region      : \(region)")
}
if let cluster {
    print("  Cluster     : enabled (node=\(cluster.selfNodeID), sync=\(Int(clusterSyncInterval))s)")
}

let server = POSIXHTTPServer(port: port, router: router)
do {
    try server.startBlocking()
} catch {
    fail("HTTP server failed: \(error.localizedDescription)")
}
