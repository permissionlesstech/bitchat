# Tri-Band Radio Fabric

bitchat's core Bluetooth LE mesh remains the universal low-power discovery, Noise XX control plane, and cross-platform Android interoperability layer. The **Tri-Band Radio Fabric** layers three complementary hardware radio bands around BLE behind `MeshTriBandTransporting` and `TriBandRadioCoordinator`:

| Band | Radio Layer | Typical Range | Throughput | Role in bitchat | Capability Bit |
|---|---|---|---|---|---|
| **Core** | Bluetooth LE Mesh | ~10–100 m | ~20–50 KB/s | Discovery, Noise XX sessions, multi-hop flood/source-routing, PTT, Android interop | Always on |
| **Band 1** | Ultra Wideband (`NearbyInteraction`) | ~0.05–30 m | Control impulses | Indoor zero-GPS centimeter **Crew Radar** & speed-of-light **Point-to-Verify** | `.uwbRanging` (`1 << 11`) |
| **Band 2** | P2P Wi-Fi (AWDL / Bonjour) | ~10–80 m | ~50–300 Mbps | Opportunistic AEAD high-speed local media bursts (`>= 16 KiB`; **1 MiB** runtime cap / `~1.13 MiB` framed per `WiFiBulkTransferService` & `FileTransferLimits`, with offer wire framing supporting up to `16 MiB`) with automatic BLE fallback | `.wifiBulk` (`1 << 1`) |
| **Band 3** | BLE-Attached LoRa (Meshtastic / RNode KISS) | ~2–40 km | ~0.3–10 kbps | City-scale off-grid bridging for Group SOS/Crew pins, Noise-sealed Courier mail, and compact messages/notices | `.loraBridge` (`1 << 12`) |

---

## Band 1: Ultra Wideband (`UWBRangingService`)

- **Authenticated Token Exchange (`NoisePayloadType.uwbHandshake = 0x23`)**: `NIDiscoveryToken` archives (`NSKeyedArchiver` with `requiringSecureCoding: true`) travel strictly inside an established Noise XX session — never in cleartext BLE announces. Outbound Point-to-Verify and Crew Radar starts fail closed unless the peer advertises `.uwbRanging`, and `VerificationSheetView` hides the Point-to-Verify card for peers without `.uwbRanging` (unless a verification session with that peer is already active), refreshing live when a connected peer toggles `.uwbRanging`.
- **Inbound Authorization Policy**:
  - **Crew Radar (`.crewRadar`)**: Answered only over an established Noise XX session whose live static key fingerprint belongs to a non-blocked current member of `groupID` in `GroupStore` (where this device is also a member) AND at least one local trust/consent signal holds: this device opened Crew Radar for `groupID` during the current session (cleared synchronously on group teardown, and on UWB disable, Stealth Mode, identity change, or panic wipe), locally created or participated in `groupID`, has Crew Radar location sharing enabled for `groupID`, or has verified or favorited the live sender. Unsolicited zero-click group invites from untrusted strangers are refused even if the invite sets `crewModeEnabled` or spoofs `creatorFingerprint`. Outbound `.crewRadar` initiations carry a fresh 16-byte `challengeNonce` echoed in `inReplyToNonce` on reciprocal replies so an awaiting peer cleanly recovers from refused/dropped offers or radio toggles as soon as the other side opens Crew Radar on a mutually authorized group — without caching refused tokens or risking echo loops.
  - **Point-to-Verify (`.proximityVerify`)**: Answered only when an authorized UWB session already exists with that peer or `VerificationSheetView` / `isPeerAuthorizedForProximityVerify` explicitly authorizes that peer.
- **Indoor Crew Radar Precision**: When a group member has an active UWB fix (`CrewRadarStore.uwbSamplesByFingerprint`), `CrewRadarSheetView` renders a cyan precision pin with live centimeter/meter distance and relative directional azimuth even with zero GPS fix (indoors, underground, or GPS-denied environments). Samples expire automatically after 10 seconds and live in RAM only.
- **Speed-of-Light Point-to-Verify + Mutual SAS (`UWBProximityVerificationPolicy`)**:
  - Requires an authenticated Noise XX session, both peers' Noise static fingerprints, and fresh mutual 16-byte nonces + UWB discovery tokens.
  - **Commit-then-reveal nonce exchange (`UWBHandshakePayload` version `2`)**: a 6-digit code only holds if neither phone can choose its nonce after it has seen the other's. The exchange is three messages inside Noise:
    1. *Commit*: the phone that starts sends its discovery token and `SHA-256("bitchat-uwb-nonce-commit-v1" || 0x00 || nonce || SHA-256(token))` in place of its nonce.
    2. *Answer*: the peer sends its own discovery token and nonce in the clear and names the commitment it answers.
    3. *Reveal*: the first phone sends its nonce and names the answer's nonce. It accepts one answer per commitment, so a later answer cannot be fitted to the revealed nonce.
  - The answering phone shows no code until the reveal opens the commitment. A reveal that does not match, or none within the token-exchange timeout, ends the attempt as failed. If both phones have started, the lexicographically smaller commitment keeps the first move and the other phone answers it; a phone that receives a larger commitment sends its own again, in case the peer never took it. A phone that has accepted an answer ignores a commitment that the same peer sent before that answer, by the peer's own clock: it only arrived late.
  - A phone answers at most `3` commitments from the same Noise identity before its own user acts again (starts, cancels, or closes the verification sheet); further ones get `stop`. Each answered commitment is a new draw of the code, so the number of draws a peer can get without the user taking part stays small.
  - Requires `distanceMeters <= 0.35 m` sustained across `3` consecutive readings within a `4.0 s` sliding window (preventing single-spike multipath false positives).
  - Once converged, both phones compute an order-independent **6-digit Short Authentication String (SAS)** (`SHA-256("bitchat-uwb-sas-v1" || sorted(fingerprints) || sorted(nonces) || sorted(tokenHashes))`) that users compare side-by-side before tapping **Codes Match · Verify**. Because UWB PHY frames do not carry Noise static keys, the Noise-bound SAS, computed from nonces fixed by the exchange above, defeats token-forwarding MITM attacks where an attacker relays discovery tokens between two nearby honest phones.
  - If a Crew Radar UWB session is already active with the peer, upgrading to Point-to-Verify answers the peer's commitment with the existing discovery token and a fresh verification nonce, so the replacement session converges cleanly.
  - **Compatibility**: Crew Radar and `stop` payloads stay on version `1`. Builds from before the commitment decode only version `1`: they drop a version `2` handshake, so starting Point-to-Verify with one ends in the token-exchange timeout. When such a build starts Point-to-Verify, its version `1` handshake (nonce in the clear, no commitment) is refused: where it would have been answered before, the phone replies `stop` and, if its user has the verification card open for that peer, says that secure UWB verification is not possible with them. No code is shown for a version `1` exchange; QR verification is unaffected.
- **Privacy & Safety**: Opt-in (`TriBandRadioSettings.uwbEnabled`, default off), hard-disabled in Stealth Mode, and synchronously torn down + RAM-wiped on panic wipe.

---

## Band 2: P2P Wi-Fi Bulk Burst (`WiFiBulkTransferService`)

- **Authenticated Negotiation (`0x24 wifiBulkOffer` / `0x25 wifiBulkAccept`)**:
  - For `.encrypted` private media `>= 16 KiB` (up to `FileTransferLimits.maxPayloadBytes` = `1 MiB`, framed within `FileTransferLimits.maxFramedFileBytes`) sent to a Noise-authenticated peer advertising `.wifiBulk`, the sender generates a fresh 256-bit ephemeral `ChaChaPoly` transfer key and single-use random 64-bit Bonjour token (`bc-<16 hex>`), computes the plaintext SHA-256 digest, starts an ephemeral `NWListener` (`includePeerToPeer = true`, `_bitchat-bulk._tcp`), and sends `WiFiBulkOfferPayload` inside Noise.
  - The receiver sends `WiFiBulkAcceptPayload(accepted: true)` only after its `NWConnection` reaches `.ready` and writes the 32-byte HMAC receiver proof (emitting `accepted: false` with `.transportUnavailable` on Local Network TCC denial or socket error so BLE fallback never stalls on the 30-second streaming timer).
  - `LiveNetworkWiFiBulkBackend` currently runs over `Network.framework` Bonjour (`includePeerToPeer = true`, AWDL/LAN) and advertises `.awdlBonjour` (`isWiFiAwareSupported == false`); `WiFiBulkTransportKind.wifiAware` (`0x01`) is reserved on the wire for future Wi-Fi Aware (NAN) support.
  - Although the offer wire framing permits up to `16 MiB`, `WiFiBulkTransferService` caps local bursts at `FileTransferLimits.maxFramedFileBytes` (`~1.13 MiB` framed / `1 MiB` file payload) and `4 MiB` aggregate across concurrent inbound transfers, declining larger offers with `.payloadTooLarge` before allocating receive buffers.
- **Per-Chunk AEAD Framing & Receiver Proof (`WiFiBulkFrameCrypto`)**:
  - Connecting receivers first send a 32-byte constant-time-verified `HMAC-SHA256` proof bound to `(transferKey, transferID, serviceToken)` before the sender consumes its single-use listener or streams ciphertext, defeating LAN connection-hijacking DoS.
  - Streams 32 KiB chunks encrypted with `ChaCha20-Poly1305` under the Noise-negotiated `transferKey`, deterministic monotonic chunk-index nonces, and AAD bound to `("bitchat-wifi-bulk-v1" || transferID || payloadSHA256 || chunkIndex || flags)`.
  - Receiver verifies full-stream SHA-256 before handing the decoded `BitchatFilePacket` directly into `BLEService.fileTransferHandler.handlePrivatePayload(...)` (preserving incoming-media quotas, validation, and delivery receipts).
- **Zero-Friction BLE Fallback**: Any decline, `2.5 s` offer timeout, or socket failure immediately cancels the ephemeral listener and falls back transparently to BLE encrypted fragmentation.
- **Privacy & Safety**: Single-use random service tokens stop advertising as soon as the peer connects (zero persistent identity on Bonjour). Hard-disabled in Stealth Mode and synchronously cancelled on panic wipe.

---

## Band 3: BLE-Attached LoRa Bridge (`LoRaBridgeService`)

- **Dual Hardware Support (`LoRaFrameCodec`)**:
  - **Meshtastic BLE GATT** (`6BA1B218-15A8-461F-9FA8-5DCAE273EAFD`): Zero-dependency protobuf encoder/decoder that runs the `ToRadio.want_config_id` → `FromRadio.config_complete_id` PhoneAPI handshake on connect (transitioning the radio from `STATE_SEND_NOTHING` into `STATE_SEND_PACKETS`) and tunnels compact bitchat chunks inside Meshtastic `PRIVATE_APP` (portnum `256`) packets with a distinct outer `MeshPacket.id` per chunk (preventing Meshtastic `PacketHistory` duplicate filtering while preserving the stable inner reassembly ID).
  - **RNode / Reticulum KISS TNC** (`6E400001-B5A3-F393-E0A9-E50E24DCCA9E` Nordic UART): Standard KISS (`0xC0`/`0xDB`) stream framing.
- **Compact Airtime Envelope & Reassembly**:
  - 11-byte header (`"BC"`, version/compressed flags, 4-byte packet ID, chunk index/total, CRC-16/CCITT-FALSE), opportunistic zlib compression, and bounded 24-slot / 240-second `LoRaReassemblyBuffer` (surviving multi-window `LongFast` airtime schedules up to 12 chunks).
- **Priority Admission & Fair-Use Duty Cycle (`LoRaRelayPolicy`)**:
  - Priority 0 (Critical): Encrypted Group messages (`groupMessage` — Crew SOS, Check-Ins, Radar pins, `<= 1200 B`).
  - Priority 1 (High): Noise-sealed offline `courierEnvelope` (`<= 1536 B`) and compact `noiseEncrypted` (`<= 768 B`).
  - Priority 2 (Normal): Compact public `message` and `boardPost` (`<= 768 B`).
  - Explicitly blocks `voiceFrame`, `fileTransfer`, `fragment`, `requestSync`, `announce`, `prekeyBundle`, and `nostrCarrier` from choking LoRa airtime.
  - Rolling 60-second frame budget (`LongFast: 6/min`, `MediumFast: 14/min`, `ShortFast: 24/min`) and 512-entry packet-ID deduplication prevent both ISM band saturation and BLE↔LoRa echo loops.
- **Privacy & Safety**: Dedicated `CBCentralManager` isolated from `BLEService`; hard-disabled in Stealth Mode (disconnecting any paired radio and withdrawing `.loraBridge` from BLE announces), cleared across identity backup restores, and disconnected, drained, and wiped synchronously on panic wipe.
