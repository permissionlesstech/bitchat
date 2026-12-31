# Request Sync Manager & V2 Packet Updates

This document details the implementation of the Request Sync Manager and updates to the V2 packet structure to improve synchronization security and attribution on iOS, mirroring the Android implementation.

## Overview

The goal of these changes is to make the request sync functionality "less blind". Previously, sync requests were broadcast, and responses were accepted without strict attribution or timestamp validation (to allow syncing old messages). This opened up potential spoofing vectors and prevented us from enforcing timestamp checks on normal traffic.

The new implementation introduces a **RequestSyncManager** to track outgoing sync requests and attributes incoming responses (RSR - Request-Sync Response) to specific peers. This allows us to:
1.  **Enforce Timestamp Validation**: Normal packets now require timestamps to be within 2 minutes of the local clock.
2.  **Exempt Solicited Sync Responses**: Packets marked as RSR are exempt from timestamp validation *only if* they correspond to a valid, pending sync request: one sent to that specific peer, or a broadcast request (see Unicast Sync below).
3.  **Prevent Unsolicited Sync Floods**: Unsolicited RSR packets are rejected.

## Protocol Changes

### Binary Protocol Updates
*   **New Flag**: `IS_RSR` (0x10) added to the packet header flags.
*   **BitchatPacket**: Updated to include `isRSR: Bool` field.
*   **Encoding/Decoding**: Updated `BinaryProtocol` to handle the new flag.

### Request Sync Payload
The `REQUEST_SYNC` packet payload (TLV encoded) has been updated to include:
*   `sinceTimestamp` (Type 0x05): filter-coverage cursor (UInt64 big-endian). The requester's GCS filter only covers packets at or after this timestamp; the responder skips older packets instead of re-sending them every round.
*   `fragmentIdFilter` (Type 0x06): targeted fragment resync (UTF-8 string). Comma-separated 16-hex-char (8-byte) fragment **stream IDs** — the ID that prefixes every fragment payload.
    *   **Requester**: when a broadcast reassembly stalls (no new fragment for 5 s), the fragment assembler reports the stream ID and a `REQUEST_SYNC` with `types = fragment` and this filter goes to each connected peer (re-requested at most every 10 s per stream). Directed reassemblies are excluded — peers only archive broadcast fragments for sync.
    *   **Responder**: when the filter is present, the fragment diff is restricted to exactly the named streams and the `sinceTimestamp` cursor is bypassed for them; the GCS filter still excludes pieces the requester already holds. Responses keep RSR marking, TTL 0, per-peer response rate limiting (8/30 s), and `REQUEST_SYNC` itself remains link-local (TTL 0, never relayed).
    *   **Bounds**: at most 60 IDs per request. Each ID encodes as 16 hex chars plus a comma separator, so the largest value is 60 × 17 − 1 = 1019 bytes, within the decoder's 1024-byte acceptance cap; oversized filter values are ignored (the rest of the request still decodes).

## Architecture

### RequestSyncManager
A new component (`Sync/RequestSyncManager.swift`) responsible for:
*   **Tracking**: Stores `peerID -> (requestedAt, lastActivityAt)` mappings for pending unicast sync requests, plus `lastBroadcastRequest` for discovery broadcast rounds.
*   **Validation**: `isValidResponse(from: PeerID, isRSR: Bool, recordActivity: Bool)` checks if an incoming RSR packet matches a pending request to that peer within the 30-second activity window (sliding up to `maxResponseLifetime = 300 s` via `recordResponseActivity(from:)` only when validated BLE sync-ingress provenance, duplicate suppression, and handler checks all succeed so multi-fragment synced media transfers do not time out mid-stream while forged, stale, replayed, unbound unauthenticated, or external-bridge RSR frames cannot hold the window open), or a discovery broadcast request within a fixed 30-second window.
*   **Cleanup**: Periodically removes expired requests.

### GossipSyncManager Updates
*   **Unicast Sync**: Instead of blind broadcasting, the periodic sync task now iterates over connected peers and sends unicast `REQUEST_SYNC` packets (addressing long-form peer IDs with `PeerID.routingData`). When links exist but no connected peer is known yet (discovery), the round sends one broadcast `REQUEST_SYNC` instead. `registerBroadcastRequest()` then accepts RSR packets from any peer for 30 seconds, because the responders are not known yet.
*   **Registration**: Before sending, requests are registered with `RequestSyncManager`.
*   **Response Marking**: When responding to a `REQUEST_SYNC`, served gossip packets (`announce`, `message`, `fileTransfer`, `boardPost`, `prekeyBundle`, `groupMessage`, and `fragment` wrapping one of those types) are explicitly marked with `isRSR = true` and `ttl = 0`.
*   **Link-Local Ingress & Fragmentation**: Directed `REQUEST_SYNC` packets (and fragments carrying `originalType == requestSync`) addressed to another peer are rejected at ingress before duplicate filtering; broadcast requests remain accepted. Oversized `REQUEST_SYNC` packets (for example, 400-byte GCS filters on smaller-MTU links or targeted `fragmentIdFilter` requests up to 1,019 bytes) may fragment link-locally with `ttl == 0` and direct-link sender binding, and are never relayed or archived in gossip.

### BLEService (Security Manager) Updates
*   **Timestamp Enforcement**: Checks `abs(now - packetTimestamp) <= 2 minutes` for standard packets, and enforces per-type retention windows on broadcast gossip payloads (such as `syncPublicMessageMaxAgeSeconds` for public messages and `syncMaxMessageAgeSeconds` for broadcast file transfers).
*   **RSR Type Allowlist, Link-Local TTL & Provenance**: If `packet.isRSR` is true, wire ingress requires `packet.ttl == 0` (RSR frames are strictly link-local and never promote to direct announces or relay multi-hop), verifies that the packet is a gossip-served broadcast payload — or a well-formed `.fragment` whose `originalType` is gossip-served and whose outer recipient is either broadcast or the local peer — checks the 2-minute future clock-skew bound first, and confirms that `RequestSyncManager` has an active response window for the responder. Non-syncable packet types (such as `leave`, `noiseHandshake`, `noiseEncrypted`, `courierEnvelope`, `ping`, `pong`, `voiceFrame`, `nostrCarrier`, or `announceV2`), nonzero-TTL RSR frames, directed non-fragment RSR packets, and foreign-addressed outer RSR fragments are rejected as `.invalidRSR`. Synced announces are additionally bounded to `syncStalePeerTimeoutSeconds` plus the 2-minute clock-skew allowance (3 minutes). For fragmented sync replies, every chunk must arrive with outer `isRSR` over a bound link before the reassembled inner packet is validated against the bound sync responder(s); unbound or mixed trains fall back to inner-author validation, and nested `originalType == fragment` envelopes are dropped.
    *   **Valid**: If allowlisted, solicited, and not future-dated beyond the 2-minute skew window, the past-timestamp skew check is skipped so historical gossip data within its type retention bound can sync.
    *   **Invalid**: If disallowed, unsolicited, future-dated, or timed out, the packet is rejected.

## Usage

These changes are integrated into `BLEService` and `GossipSyncManager`. No external API changes are required for clients, but all peers must be updated to support the new `IS_RSR` flag and protocol logic to participate in the secure sync process.
