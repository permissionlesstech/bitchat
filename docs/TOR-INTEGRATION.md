# Tor integration

## Overview

Tor routing **defaults ON everywhere** — in both **Everyday Mode** and **Stealth Mode** (disabling it is an explicit opt-out in Settings → Connectivity; Stealth Mode locks Tor ON). When Tor routing is enabled, all app-managed internet traffic is routed fail-closed through Tor: when Tor is wanted but not ready, requests queue or abort rather than falling back to clearnet.

Tor is provided by **Arti, in-process**, vendored as a Swift package under `localPackages/Arti` wrapping a Rust static-library xcframework. There is no `tor` binary, no `torrc`, and no control port. A SOCKS5 listener on `127.0.0.1` is the only network interface. The app asks for port 0, so the system picks a free port on each Arti start, and the listener accepts only clients that know a random secret made for that start.

## Key pieces

- **`TorManager`** — owns the Arti client and its data directory under Application Support, passes the live SOCKS port and secret to `TorURLSession` (`configureProxy(port:authSecret:)`), tracks foreground/dormant state, and provides `awaitReady()` (default timeout `TorManager.defaultBootstrapTimeout` = 75s).
  - `torEnforced` is compile-time: true unless `BITCHAT_DEV_ALLOW_CLEARNET` is defined. It is not set anywhere in `Configs/` or the project file, so release builds enforce.
  - `isStarting` and `bootstrapProgress` describe an attempt in flight.
  - `bootstrapDidStall` becomes true when an attempt spends its whole 75-second deadline without completing, and posts `.TorBootstrapDidStall`. This is the state a network that blocks Tor produces, and it is deliberately distinct from `isStarting`: without it the UI says "starting tor…" indefinitely. It is cleared on each new start or restart.
  - Interface transitions (e.g. Wi-Fi ↔ Cellular) and macOS system wake trigger `handleNetworkPathChange(interfaceChanged:)` / `restartArti()` via `NetworkActivationService` and `AppRuntime` so stalled circuits recover cleanly without duplicate `NWPathMonitor` instances.
  - When the app goes to background, `goDormantOnBackground()` marks Tor not ready and puts a running Arti into `DormantMode::Soft` (`arti_go_dormant`). The return to foreground still restarts Arti, because suspension can break its guard connections. A push or background-refresh wake that needs Tor also restarts it. `arti_wake` runs only when a start finds Arti already running.
- **`TorURLSession`** — when Tor is on, lazily creates one ephemeral SOCKS5 `URLSession` per isolation context. When Tor is explicitly turned off, it uses one unproxied ephemeral session for everything. `setProxyMode(useTor:)` is driven by `NetworkActivationService`.
  - `TorURLSession.IsolationContext` is the full list of contexts. Account DMs, public feed reads, each geohash, courier drops, the relay directory, Cashu, and push each have their own. Blossom has four: public and DM, upload and download.
  - Each session sends RFC 1929 credentials. The username names the context. The password is the Arti secret, an epoch nonce, and a per-context counter after a rotation. `rebuild()` changes the nonce for all contexts, and `rotateSession(for:)` raises the counter of one context.
  - `arti-bitchat/src/socks.rs` gives each credential pair its own Arti isolation token (`StreamPrefs::set_isolation(...)`), so different contexts do not share circuits.
- **`NetworkActivationService`** — decides whether Tor and Nostr networking may run at all. Tor starts when the activation policy permits it (or a post-panic push unregister holds a temporary Tor lease) *and* the Tor preference is on. `persistedTorPreference(in:)` is a `nonisolated` read of that preference for callers off the main actor.

## Complete outbound network inventory

Every app-initiated HTTP/WebSocket call site routes through `TorURLSession`:

1. **`NostrRelayManager`** — Nostr relay WebSockets (private messages, geochat, Place Feed, Home Feed, presence heartbeats, profile metadata, NIP-65 relay lists), with periodic WebSocket keepalive pings to detect dead Tor circuits.
2. **`GeoRelayDirectory`** — geohash relay directory CSV refresh (only forces refresh after retry backoff, avoiding routine restart beacons).
3. **`BlossomMediaService`** — Blossom media uploads and downloads (with tap-to-load in `BlossomMediaAttachmentView` to prevent zero-click media fetches).
4. **`CashuMintClient`** — Cashu ecash mint API requests.
5. **`PushWakeupService`** — silent push relay webhook registration (disabled in Stealth Mode). The panic-wipe unregister goes only over Tor, under a temporary Tor lease that does not connect the relays. If Tor was off, the app sends no unregister.

Non-`URLSession` OS-level network surfaces:
- **Apple Maps reverse geocoding (`CLGeocoder` in `LocationStateManager`)** — resolves human-readable place names for GPS/bookmarked geohashes. **Suppressed in Stealth Mode** so coordinates never leave the device via Apple clearnet services.
- **Apple Push Notification service (APNs)** — OS-managed push wakeup delivery when opted in; disabled in Stealth Mode.

## The Tor preference is user-visible

There is a **Tor Routing** toggle in Settings, persisted under `networkActivationService.userTorEnabled`, coordinated with Privacy Mode (`Everyday` vs `Stealth`):

- Fresh installs default to **Everyday Mode** with **Tor ON** (`userTorEnabled` unset → defaults `true`, fail-closed). No outbound network calls run until `NetworkActivationService.basePolicyAllowed()` is true. One of these is enough: location permission, a mutual favorite, an open location channel, a direct Nostr route to a peer, a multi-member group (an invite from a stranger alone does not count), a followed Nostr account, or an enabled Public Handle. The rule does not read the privacy mode, so a follow also opens the network in Stealth Mode, over Tor.
- **Stealth Mode** enforces Tor ON (`userTorEnabled = true`, fail-closed), disables disk history persistence, disables read receipts and push wakeups, suppresses clearnet `CLGeocoder`, and arms triple-tap panic wipe.
- Upgrades from 1.x run `PrivacyModeSettings.migrateLegacyInstallIfNeeded()` before startup networking, pinning `.stealth` + RAM-only history for 1.x users who relied on 1.x's defaults (or preserving explicit `userTorEnabled = false`).

Turning Tor off is a real change in exposure, not a performance tweak. Every fail-closed guard is conditioned on the preference, so with it off:

- relay WebSockets connect directly, and every relay operator sees the device IP — including relays carrying private messages;
- a relay that holds the account's inbox subscription sees the outgoing gift wraps and acks arrive from the same IP address, so it can link each one to the account that sent it. With Tor on they leave on a circuit of their own (`giftWrapSend`, and `ownKeyGiftWrapSend` for linked-device copies), apart from the `.nostrDM` circuit that names the account key;
- Blossom media fetches (still tap-to-load), Cashu mint requests, push webhook registration, and the geo-relay directory fetch also go direct.

The settings UI states this while the toggle is off.

Some separations exist only as separate Tor circuits, so they are lost with Tor off, when every socket comes from one IP address. Courier drop tags are one of them. With Tor on, each UTC day's tags are requested on a circuit of their own, the device's own tag apart from the tags of the peers it watches for, and drops are published on a circuit that asks for nothing (`BridgeCourierService.DropWatch`). With Tor off, a relay can link a device's tags across days and link its drops to the tags it watches.

`GeoRelayDirectory` keys its Tor wait on the *preference*, not on live readiness, and this distinction is load-bearing. With Tor off, waiting for a client that has been shut down would spend the full bootstrap timeout on every refresh and freeze the directory on its cached copy. With Tor on but not ready, the wait must still fail so the fetch is skipped rather than silently leaking the IP.

## Relays

Private messages target the built-in relay set plus any relays added by hand (`NostrRelaySettings`, capped at 8). The built-in set is four well-known clearnet hostnames, so adding custom `wss://` or `.onion` relays lets users work around filters blocking those hosts. Cleartext `ws://` is rejected on clearnet hosts and only permitted for `.onion` addresses; `arti-client` is built with `onion-service-client` (`allow_onion_addrs(true)`) so v3 `.onion` relays route natively over Tor. When every one of these DM relays fails over Tor, `NostrRelayManager` gives the `.nostrDM` context a fresh circuit (`TorURLSession.rotateSession(for:)`) and tries again. After two such failed rounds while the app is in the foreground and Tor still reports ready, it restarts Arti, on the theory that its guard connections went dead without Tor noticing. A second restart can follow 120 seconds after the first, and each later gap is twice the one before, up to 30 minutes, until a DM relay connects. This keeps a relay-side block, which a restart cannot fix, from restarting Arti every two minutes.

## Restart notifications and session rebuilds

For bootstrap retries, foreground recovery, and network interface changes, `TorManager` clears `isReady` and `socksReady` synchronously before scheduling a restart. This keeps callers from opening sockets on the old Arti instance while the restart task waits to run.

1. **Disconnect before stopping Arti.** If the restart is still current, `restartArti()` clears readiness again, rebuilds `TorURLSession`, and posts `.TorWillRestart` in one uninterrupted turn on the main actor. `NostrRelayManager` must disconnect synchronously so cancellation callbacks from the old sockets cannot count as failed reconnects.
2. **Wait for the new instance.** The relay manager clears reconnect backoff without opening sockets. If network activation is disabled, it fires pending end-of-stored-events (EOSE) callbacks immediately. Otherwise it restarts their fallback timers and, in the foreground, saves the relay keys for reconnection. The keys have no timeout of their own. If bootstrap stalls (`.TorBootstrapDidStall`), the EOSE timers still fire.
3. **Reconnect when ready.** On the next start, `startIfNeeded()` posts `.TorWillStart`. `TorManager` passes the bound port and per-run secret to `configureProxy(port:authSecret:)` before setting `socksReady`. Once SOCKS is ready and bootstrap reaches 100%, it resumes waiters and posts `.TorDidBecomeReady`. The relay manager receives this asynchronously on the main queue and rechecks readiness before reconnecting.

`configureProxy(port:authSecret:)` cancels cached Tor sessions and rotates the isolation nonce only when the port or secret changes. A full `TorURLSession.rebuild()` cancels **all** cached sessions, including the direct session, and rotates the nonce. It preserves the proxy settings and active geohash reference counts.

- `TorManager` rebuilds on restart, in `shutdownCompletely()`, and in `wipeStateDirectoryForPanic()`. `NetworkActivationService.stopForPanic()` also rebuilds explicitly before shutdown.
- `TorURLSession.setProxyMode(useTor:)` rebuilds when the mode changes.
- On iOS foreground recovery and macOS wake, `AppRuntime` rebuilds **before** waiting for Tor or reconnecting directly. Rebuilding after the wait would cancel requests that started as soon as Tor became ready.
- Background push wakes are the exception. If Tor was initially unready and the foreground has not taken over, `AppRuntime` rebuilds once after Tor becomes ready, then immediately resets the relay connections.

## Artifact maintenance

- Binary provenance, rebuild steps, and current hashes: `docs/ARTI-BINARY-PROVENANCE.md`, enforced by `.github/workflows/arti-provenance.yml`.
- The xcframework must include iOS device, iOS simulator, and macOS arm64 slices.
- Any refresh reviews the Rust source, `Cargo.lock`, generated header, build script, and new hashes together. A binary-only update is not acceptable.

## Known gaps in Arti (`localPackages/Arti/arti-bitchat`)

1. **No bridges or pluggable transports:** `arti-client` is built with `default-features = false` and features `["tokio", "rustls", "onion-service-client"]` — no `pt-client`, no `bridge-client` — and `arti-bitchat/src/lib.rs` bootstraps from stock configuration with no bridge lines and no configurable directory authorities. In a network that blocks public Tor relays/authorities, bootstrap stalls at 75s (reported cleanly to the user while BLE mesh continues working), and obfs4/snowflake/meek are not yet available.

## Dev bypass (local only)

Define the Swift compiler flag `BITCHAT_DEV_ALLOW_CLEARNET` to allow direct network access without Tor while developing. Never enable it in release builds.
