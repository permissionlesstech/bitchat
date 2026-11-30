# bitchat-push-gateway

Zero-knowledge, open-source Nostr → APNs push bridge for BitChat.

- **Blind to plaintext & senders:** Watches kind-1059 gift wraps (already end-to-end encrypted and ephemeral-key signed) on BitChat's default DM relays and forwards opaque ciphertext with a generic `"New private message"` APNs alert so iOS wakes immediately (even in Low Power Mode or when force-quit).
- **30-day inactivity TTL:** Device token registrations automatically expire after 30 days without refresh (`PUSH_TTL_DAYS`, default `30`), in addition to immediate `/v1/unregister` removal and automatic APNs `410`/`Unregistered` cleanup.
- **Cross-platform Swift:** Zero third-party dependencies on macOS (`CryptoKit` + `URLSession`), and native SwiftNIO HTTP/2 + WebSockets on Linux (`swift-crypto` + `async-http-client` + `websocket-kit`) for Fly.io deployment.
- **Auto sandbox/production routing:** Routes Xcode Debug builds (`sandbox: true`) to `api.sandbox.push.apple.com` and TestFlight / App Store builds (`sandbox: false`) to `api.push.apple.com` automatically.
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

Then on your iPhone in **BitChat → Settings → Wallet & Sync**:
1. Make sure Privacy Mode is **Everyday** (push is always disabled in Stealth Mode).
2. Toggle **Background Push Wake-Ups** ON.
3. Enter `https://<APP_NAME>.fly.dev` and tap **Save**.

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
