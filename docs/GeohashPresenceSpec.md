# Geohash Presence Specification

## Overview

The Geohash Presence feature provides a mechanism to track online participants in geohash-based location channels. It uses a dedicated ephemeral Nostr event kind to broadcast "heartbeats," ensuring accurate and privacy-preserving online counts.

## Nostr Protocol

### Event Kind
A new ephemeral event kind is defined for presence heartbeats:
- **Kind:** `20001` (`GEOHASH_PRESENCE`)
- **Type:** Ephemeral (not stored by relays long-term)

### Event Structure
The presence event mimics the structure of a geohash chat message (Kind 20000) but without content or nickname metadata, to minimize overhead and focus purely on "liveness".

```json
{
  "kind": 20001,
  "created_at": <timestamp>,
  "tags": [
    ["g", "<geohash>"]
  ],
  "content": "",
  "pubkey": "<geohash_derived_pubkey>",
  "id": "<event_id>",
  "sig": "<signature>"
}
```

*   **`content`**: Must be empty string.
*   **`tags`**: Must include `["g", "<geohash>"]`. Should NOT include `["n", "<nickname>"]`.
*   **`pubkey`**: The ephemeral identity derived specifically for this geohash (same as used for chat messages).

## Client Behavior

### 1. Broadcasting Presence

Outside Stealth Mode, clients MUST broadcast Kind 20001 presence events when the app is open and location access is authorized, regardless of which screen the user is viewing. Clients in Stealth Mode MUST NOT broadcast presence.

*   **Global Heartbeat:**
    *   **Trigger:** Application start / initialization, or whenever location (available geohashes) changes.
    *   **Frequency:** Randomized loop interval between **40s and 80s** (average 60s).
    *   **Scope:** Sent to *all* geohash channels corresponding to the device's *current physical location*.
    *   **Privacy Restriction:** Presence MUST ONLY be broadcast to low-precision geohash levels to protect user privacy. Specifically:
        *   **Allowed:** `REGION` (precision 2), `PROVINCE` (precision 4), `CITY` (precision 5).
        *   **Denied:** `NEIGHBORHOOD` (precision 6), `BLOCK` (precision 7), `BUILDING` (precision 8+).
    *   **Decorrelation:** Individual broadcasts within a heartbeat loop must be separated by random delays (e.g., 2-5 seconds) to prevent temporal correlation of public keys across different geohash levels. The main loop delay is adjusted to maintain the target average cadence.

### 2. Subscribing to Presence

Clients must update their Nostr filters to listen for both chat and presence events on geohash channels.

*   **Filter:**
    *   `kinds`: `[20000, 20001]`
    *   `#g`: `["<geohash>"]`

### 3. Participant Counting

The "online participants" count shown in the UI aggregates unique public keys from both presence heartbeats and active chat messages.

*   **Logic:**
    *   Maintain a map of `pubkey -> last_seen_timestamp` for each geohash.
    *   Update `last_seen_timestamp` upon receiving a valid **Kind 20001 (Presence)** OR **Kind 20000 (Chat)** event.
    *   A participant is considered "online" if their `last_seen_timestamp` is within the last **5 minutes**.

### 4. UI Presentation

One rule covers every channel in the channel list, at every geohash precision level.

*   **Rule:** Show the participant count only when it is above `0`. Do not show `0` or a placeholder such as `?`.
*   **Reasoning:** No count means that nobody was heard in the last 5 minutes, not that nobody is there. This matters most in high-precision channels (Neighborhood, Block, Building), because clients do not announce themselves there.

### 5. Implementation Details (Android Reference)

*   **`NostrKind.GEOHASH_PRESENCE`**: Added constant `20001`.
*   **`NostrProtocol.createGeohashPresenceEvent`**: Helper to generate the event.
*   **`GeohashViewModel`**:
    *   `startGlobalPresenceHeartbeat()`: Coroutine that `collectLatest` on `LocationChannelManager.availableChannels`.
    *   Implements randomized loop logic (40-80s) and per-broadcast random delays (2-5s).
    *   Filters channels by `precision <= 5` before broadcasting.
*   **`GeohashMessageHandler`**:
    *   Refactored `onEvent` to update participant counts for both Kind 20000 and 20001.
*   **`LocationChannelsSheet`**:
    *   Shows the participant count only when it is above `0`.

## Benefits

*   **Accuracy:** Counts reflect both active listeners (via heartbeats) and active speakers (via messages). Clients in Stealth Mode send no heartbeats, so counts can leave out listeners.
*   **Privacy:** High-precision location presence is NOT broadcast. Temporal correlation between different levels is obfuscated via random delays.
*   **Consistency:** "Online" status is maintained globally while the app is open. This does not apply in Stealth Mode.
*   **Transparency:** The channel list never shows `0`, because a client cannot know that a channel is empty.
