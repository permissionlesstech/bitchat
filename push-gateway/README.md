# bitchat-push-gateway

Zero-knowledge, open-source Nostr → APNs push bridge for BitChat.

- **Blind to plaintext & senders:** Watches kind-1059 gift wraps (already end-to-end encrypted and ephemeral-key signed) on BitChat's default DM relays and forwards opaque ciphertext with a generic `"New private message"` APNs alert so iOS wakes immediately (even in Low Power Mode or when force-quit).
- **30-day inactivity TTL:** Device token registrations automatically expire after 30 days without refresh (`PUSH_TTL_DAYS`, default `30`), in addition to immediate `/v1/unregister` removal and automatic APNs `410`/`Unregistered` cleanup.
- **Cross-platform Swift:** Zero third-party dependencies on macOS (`CryptoKit` + `URLSession`), and native SwiftNIO HTTP/2 + WebSockets on Linux (`swift-crypto` + `async-http-client` + `websocket-kit`) for Fly.io deployment.
- **Auto sandbox/production routing:** Routes Xcode Debug builds (`sandbox: true`) to `api.sandbox.push.apple.com` and TestFlight / App Store builds (`sandbox: false`) to `api.push.apple.com` automatically.
- **Zero-DB global clustering on Fly.io:** Automatically discovers sibling Fly Machines over Fly's private 6PN IPv6 mesh (`<FLY_APP_NAME>.internal`), replicates registrations and HMAC-SHA256 hashed unregistration tombstones (retained for `PUSH_TTL_DAYS` so offline peers cannot resurrect deleted tokens, without writing plaintext pubkeys or device tokens) on a dedicated internal 6PN port (`INTERNAL_PORT=8788`, off the public `PORT=8787` listener), partitions Nostr relay subscriptions with Rendezvous hashing (so each pubkey has a single active pusher with automatic failover), and sets `apns-collapse-id` to deduplicate any brief handoff overlap. In standalone mode (`CLUSTER_ENABLED=false`), unregistration writes zero tombstones.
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

# 3. Upload your .p8 key as an encrypted Fly secret (replace XXXXXXXXXX with your 10-char Key ID)
fly secrets set --app "$APP" \
  APNS_KEY_ID=XXXXXXXXXX \
  APNS_KEY_BASE64="$(base64 -i ~/Downloads/AuthKey_XXXXXXXXXX.p8 | tr -d '\n')"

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
# Example: {"cluster_peers":6,"ok":true,"owned_pubkeys":18,"region":"sjc","registered_pubkeys":104,"relays":4}
```

Optional cluster environment variables (all automatic on Fly.io by default):
- `CLUSTER_SYNC_INTERVAL_SECONDS` — peer discovery + anti-entropy sync interval (default `15`).
- `CLUSTER_SECRET` — explicit shared secret for `/internal/*` peer auth (defaults to a `.p8`-derived fallback with a loud startup warning; set `fly secrets set CLUSTER_SECRET="$(openssl rand -hex 32)"` first, then enable `REQUIRE_EXPLICIT_CLUSTER_SECRET=1` in `push-gateway/fly.toml`).
- `STORE_DIGEST_KEY` & `STORE_DIGEST_KEY_PREVIOUS` — dedicated secret (and optional rotation key) for HKDF-derived tombstone and delivery-dedup HMAC keys, decoupled from `CLUSTER_SECRET` and APNs `.p8` rotation. When unset, standalone deploys persist a random `0600` key at `<stateDir>/.digest-key` and clustered deploys fall back to `CLUSTER_SECRET` or the `.p8`-derived token. If you later promote a standalone volume into a multi-node cluster, copy `<stateDir>/.digest-key` into `STORE_DIGEST_KEY` (or `STORE_DIGEST_KEY_PREVIOUS`) across all peers so peers can match existing delivery markers. While `STORE_DIGEST_KEY_PREVIOUS` is set on a cluster, nodes dual-write digests under both keys so un-upgraded peers still recognize new tombstones and delivery markers during rolling deploys; once unset, writes return to a single primary digest.
- `REQUIRE_EXPLICIT_CLUSTER_SECRET=1` — fail closed at startup if clustering is enabled and `CLUSTER_SECRET` is unset (commented in `fly.toml` until `CLUSTER_SECRET` is provisioned in Fly secrets).
- `INTERNAL_PORT` (default `8788` in `push-gateway/fly.toml`, plus optional `INTERNAL_BIND_HOST`) — serves `/internal/*` cluster endpoints on a dedicated private 6PN TCP port and removes `/internal/*` from the public `PORT` (`8787`) listener.
- `CLUSTER_ENABLED=false` — disable peer discovery and run standalone.
- `CLUSTER_SELF_URL` & `CLUSTER_PEERS` — comma-separated static peer URLs for local or non-Fly multi-node testing.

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
