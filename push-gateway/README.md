# bitchat-push-gateway

Content-blind, open-source Nostr → APNs push bridge for BitChat.

- **Content-blind (not strictly zero-knowledge):** Watches kind-1059 gift wraps (already end-to-end encrypted and ephemeral-key signed) on BitChat's default DM relays and forwards opaque ciphertext with a generic `"New private message"` APNs alert so iOS wakes immediately (even in Low Power Mode or when force-quit). The gateway cannot decrypt NIP-17 gift wraps or learn sender identities, while persisting active `Nostr pubkey → APNs device token` mappings (Apple-linkable) and kind-1059 `seenEventIDs` (72h deduplication) in `/data/registrations.json` (plus its companion `.wal`).
- **30-day inactivity TTL:** Device token registrations automatically expire after 30 days without refresh (`PUSH_TTL_DAYS`, default `30`), in addition to immediate `/v1/unregister` removal and automatic APNs `410`/`Unregistered` cleanup.
- **Cross-platform Swift:** Zero third-party dependencies on macOS (`CryptoKit` + `URLSession`), and native SwiftNIO HTTP/2 + WebSockets on Linux (`swift-crypto` + `async-http-client` + `websocket-kit`) for Fly.io deployment.
- **Auto sandbox/production routing:** Routes Xcode Debug builds (`sandbox: true`) to `api.sandbox.push.apple.com` and TestFlight / App Store builds (`sandbox: false`) to `api.push.apple.com` automatically.
- **Zero-DB global clustering on Fly.io:** Automatically discovers sibling Fly Machines over Fly's private 6PN IPv6 mesh (`<FLY_APP_NAME>.internal`), replicates registrations and LWW unregistration tombstones (SHA-256 digests, no pubkey or token) across regions, partitions Nostr relay subscriptions with Rendezvous hashing (so each pubkey has a single active pusher with automatic failover), and sets `apns-collapse-id` to deduplicate any brief handoff overlap.
- **Note on APNs signing:** Apple only accepts pushes signed with the `.p8` key belonging to the app's Apple Developer Team. App Store builds are pinned to Permissionless Tech's gateway (`https://bitchat-push.fly.dev`); self-hosting applies to forks or custom Debug builds signed with your own Team ID and `.p8` key.

## 1. Deploy 24/7 on Fly.io (Recommended)

From the **repository root** (never commit your `.p8` file—it is stored encrypted in Fly secrets):

```sh
# 1. Install flyctl & sign in
curl -L https://fly.io/install.sh | sh
fly auth login

# 2. Create your app & persistent volume (replace <APP_NAME> if "bitchat-push" is taken)
APP=bitchat-push
fly apps create "$APP"
fly volumes create bitchat_push_data --app "$APP" --region sjc --size 1

# 3. Upload your .p8 key and a random cluster auth secret as encrypted Fly secrets
# (replace XXXXXXXXXX with your 10-char Key ID)
fly secrets set --app "$APP" \
  APNS_KEY_ID=XXXXXXXXXX \
  APNS_KEY_BASE64="$(base64 -i ~/Downloads/AuthKey_XXXXXXXXXX.p8 | tr -d '\n')" \
  CLUSTER_SECRET="$(openssl rand -hex 32)"

# 4. Build on Fly's remote builder & deploy
fly deploy . --app "$APP" --config push-gateway/fly.toml --dockerfile push-gateway/Dockerfile
```

Verify it is healthy:
```sh
curl "https://${APP}.fly.dev/health"
```

### Scale Globally Across Regions (High Availability)

Once the first machine is running, deploy this code first (`fly deploy ...`), then clone it into additional Fly.io regions. Each clone automatically gets its own local `bitchat_push_data` volume, pulls the full registration snapshot on boot over Fly's private 6PN IPv6 network, and joins the Rendezvous sharding ring — no external database or extra Fly secrets required:

```sh
# 1. Deploy the latest multi-region build first
fly deploy . --app "$APP" --config push-gateway/fly.toml --dockerfile push-gateway/Dockerfile

# 2. Find your existing machine ID
fly machine list --app "$APP"

# 3. Clone into global regions (replace <MACHINE_ID>)
# Minimal 3-region set: sjc (existing), fra, sin
# Broad 6-region set:   sjc (existing), iad, fra, sin, gru, syd
for region in iad fra sin gru syd; do
  fly machine clone <MACHINE_ID> --app "$APP" --region "$region"
done
```

Verify cluster membership and per-region shard ownership:
```sh
curl "https://${APP}.fly.dev/health"
# Example: {"cluster_peers":6,"connected_relays":4,"ok":true,"owned_pubkeys":18,"region":"sjc","registered_pubkeys":104,"relays":4}
```

Cluster environment variables (configured in the shipped `fly.toml` by default):
- `CLUSTER_SYNC_INTERVAL_SECONDS` — peer discovery + anti-entropy sync interval (default `15`; the shipped `fly.toml` sets `60`).
- `CLUSTER_SECRET` — explicit shared secret for `/internal/*` peer auth (**required** by the shipped `fly.toml`, which sets `REQUIRE_EXPLICIT_CLUSTER_SECRET=1`; when `REQUIRE_EXPLICIT_CLUSTER_SECRET` is disabled and `CLUSTER_SECRET` is unset, falls back to a SHA-256 key derived from `APNS_KEY_BASE64`, and `/internal/*` always rejects public proxy requests carrying `Fly-Client-IP`).
- `REQUIRE_EXPLICIT_CLUSTER_SECRET=1` — fail closed at startup if clustering is enabled and `CLUSTER_SECRET` is unset (enabled in the shipped `fly.toml` so cluster auth never falls back to key derivation from `APNS_KEY_BASE64`).
- `INTERNAL_PORT` (and optional `INTERNAL_BIND_HOST`) — serve `/internal/*` cluster endpoints on a dedicated internal TCP port and remove `/internal/*` from the public `PORT` listener. The shipped `fly.toml` sets `8788`.
- **Upgrading to explicit `CLUSTER_SECRET` (or from a version without hashed tombstones or `INTERNAL_PORT`):** old and new machines cannot sync with each other. Stage `CLUSTER_SECRET` with `fly secrets set --stage`, then deploy all machines at once with `fly deploy --strategy immediate`. Expect a short outage.
- `CLUSTER_ENABLED=false` — disable peer discovery and run standalone.
- `CLUSTER_SELF_URL` & `CLUSTER_PEERS` — comma-separated static peer URLs for local or non-Fly multi-node testing.

Optional limits. The hourly limits count only pubkeys that are not registered yet, separately on each machine:
- `REGISTER_MAX_NEW_PER_IP_PER_HOUR` — new pubkeys per client IP (default `120`). The app registers through Tor by default, so many users can share one exit IP.
- `REGISTER_MAX_NEW_PER_HOUR` — new pubkeys from all IPs together (default `600`).
- `REGISTER_MIN_POW_BITS` — NIP-13 proof of work required for a new pubkey (default `0`, off). The app does not send proof of work yet, so any other value blocks its new users.
- `RELAY_MAX_PUBKEYS_PER_SUB` — pubkeys in one relay subscription (default `512`, at most `2048`).

Then on your iPhone in **BitChat → Settings**:
1. Make sure Privacy Mode is **Everyday** (push is always disabled in Stealth Mode).
2. Under **NOTIFICATIONS**, toggle **Background Notifications** ON.
3. *(Debug builds only)* Expand **Advanced & Network** at the bottom of Settings, enter `https://<APP_NAME>.fly.dev` under **Custom Push Gateway**, and tap **Save**. *(Release / App Store builds are pinned to `https://bitchat-push.fly.dev` because Apple APNs requires the publisher's `.p8` key.)*

## 2. Run Locally on Your Mac with Your `.p8` Key

Point directly at your `.p8` via `APNS_KEY_PATH` (Key ID is inferred automatically from `AuthKey_<KEYID>.p8`):

```sh
APNS_KEY_PATH=~/Downloads/AuthKey_XXXXXXXXXX.p8 \
PORT=8787 \
swift run --package-path push-gateway
```

## Tests

```sh
swift test --package-path push-gateway
```
